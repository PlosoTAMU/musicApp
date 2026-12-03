// Twin of Sync/PlaybackSyncEngine.swift. All local mutations flow through this
// class, so owner publishes are explicit and loop-free by construction.
import { Firestore } from "firebase/firestore";
import { SessionCoordinator } from "./coordinator";
import { QueueSync, rebase } from "./queueSync";
import { CommandBus, Command } from "./commandBus";
import { LocalPlayer, LocalTrack, scanLibrary, resolve, toRef, relocate } from "./player";
import {
  PlaybackState, SessionState, TrackRef, DEVICE_ID, positionAt,
  sameId, sessionIdle, liveRemoteOwner, SEAT_TAKEN,
  transferPending, knownDurationMs,
} from "./protocol";
import { serverClock } from "./serverClock";
import type { PlayHistory } from "./playHistory";
import type { PlayCtx } from "./playLog";

export class SyncEngine {
  readonly player = new LocalPlayer();
  readonly queueSync: QueueSync;
  readonly commands: CommandBus;

  library: LocalTrack[] = [];
  ghostQueue: TrackRef[] = [];
  onChange?: () => void;
  onLibraryChange?: () => void;      // hook for the replicator's up-sync

  // Back-nav history — twin of AudioPlayerManager.previousQueue. Built only by
  // natural advance / "next" (trackEnded), NOT by a direct library click, so it
  // matches iOS play() which leaves previousQueue untouched. Owner-local, like
  // iOS (a fresh owner after handover starts with empty history).
  private history: LocalTrack[] = [];
  /** Listening history logger (ui.ts sets it); absent in tests. */
  playHistory?: PlayHistory;
  private static readonly HISTORY_MAX = 100;

  private pushHistory(t?: LocalTrack) {
    if (!t) return;
    this.history.push(t);
    if (this.history.length > SyncEngine.HISTORY_MAX) this.history.shift();
  }

  /** Owner-local play history, oldest→newest (most recent last) — twin of iOS
   *  previousQueue. Read-only for the queue panel's "Previously Played". A
   *  follower's is empty, so the section is owner-only, like iOS. */
  get previousTracks(): readonly LocalTrack[] { return this.history; }

  /** Click a "Previously Played" row: push the current track onto history so
   *  ⏮ (or re-tapping) returns to it, then play the chosen one. Twin of iOS
   *  tapping a Previous row → play(track). */
  async playFromHistory(t: LocalTrack) {
    this.pushHistory(this.player.current);
    await this.playLocal(t);
  }

  /** Twin of the iOS auto-disable sites (addToQueue / queuePlaylist /
   *  injectAtFrontOfQueue / playFromQueue): any queue-driven action turns the
   *  local loop off so queued songs actually advance instead of silently
   *  repeating the current track forever. */
  private autoDisableLoop() {
    if (!this.player.loop) return;
    this.player.loop = false;
    this.onChange?.();
  }

  /** Injected by ui.ts — maps a yt id to the current crop window. */
  cropLookup: (yt?: string) => { startMs?: number; endMs?: number } = () => ({});

  private applyCrop(t: LocalTrack) {
    const { startMs, endMs } = this.cropLookup(t.yt);
    this.player.setCrop(startMs, endMs);
  }

  /** Re-apply crop after a metadata push so the live position stays correct. */
  refreshCurrentCrop() {
    if (this.player.current) this.applyCrop(this.player.current);
  }

  constructor(db: Firestore, readonly coord: SessionCoordinator) {
    this.queueSync = new QueueSync(db, () => coord.ref);
    this.commands = new CommandBus(db, () => coord.ref);

    this.player.onEnded = () => { this.playHistory?.logger.willChange("done"); this.trackEnded(); };
    this.player.onChange = () => this.onChange?.();
    // Listening history: every track start, play/pause and stop on THIS
    // device's element (spec §2.3). Followers never play, so never log.
    this.player.onStart = (t, paused) =>
      this.playHistory?.trackStarted(t, this.knownDurMs.get(t.id) ?? 0, !paused);
    this.player.onPlayState = p => this.playHistory?.logger.setPlaying(p);
    this.player.onStop = () => this.playHistory?.logger.stop();

    coord.onDeposed = () => {          // audio transfers, never double-plays
      this.playHistory?.logger.stop("handoff");
      this.player.pause();
      this.commands.stop();
    };
    // Seat cleared while we were unreachable (sleep / network blip), nobody
    // took it: if audio is still coming out of this device, it IS the owner —
    // reclaim rather than yield. Paused ⇒ simply stay a follower; the session
    // reads "paused at <pos>, Play Here to continue" (sync-audit-5 S3).
    coord.onSeatCleared = () => {
      this.commands.stop();
      if (this.player.playing) void this.reclaimSeat();
      else this.onChange?.();
    };
    coord.onRemote = (s, isEcho) => this.handleRemote(s, isEcho);

    // The first publish of a track fires before <audio> knows its length, so
    // it carried dur: 0 and followers showed 0:00 with a dead progress bar
    // until the 30 s anchor refresh (sync-audit-5 S1). Re-publish once the
    // element reports a real duration.
    this.player.onDuration = () => {
      if (this.player.durMs > 0) this.playHistory?.logger.setDur(this.player.durMs);
      if (coord.role === "owner" && this.player.current && this.player.durMs > 0) this.publish();
    };

    // Anchor refresh — bounds follower extrapolation drift to ≤30 s.
    setInterval(() => {
      if (coord.role === "owner" && this.player.playing) this.publish();
    }, 30_000);

    let wasOnline = true;
    setInterval(() => {
      if (!wasOnline && coord.online) this.queueSync.onOnline();
      wasOnline = coord.online;
    }, 1_000);
  }

  /** Rescan the folder, then re-point everything holding a track at the
   *  fresh entries so a rename shows up at once in Now Playing, Up Next and
   *  history. `moved` maps old → new absolute path for a rename made here —
   *  ids are path hashes, so an untagged file has nothing else to match on. */
  loadLibrary(root: string, moved?: Map<string, string>) {
    this.library = scanLibrary(root);
    const find = (t: LocalTrack) => relocate(t, this.library, moved);
    const cur = this.player.current;
    const next = cur && find(cur);
    if (cur && next) {
      this.player.rebind(next);
      // Followers show the published name — republish a rename right away.
      if (next.id !== cur.id || next.name !== cur.name) this.publish();
    }
    this.history = this.history.map(t => find(t) ?? t);
    const q = this.coord.remote?.queue;
    if (q) {
      this.ghostQueue = q.filter(r => !resolve(r, this.library));
      this.player.queue = q.map(r => resolve(r, this.library)).filter((t): t is LocalTrack => !!t);
    }
    this.onChange?.();
    this.onLibraryChange?.();
  }

  becomeCommandTarget() {
    this.commands.start(cmd => this.applyLocal(cmd));
  }

  /** Reclaim an emptied seat. onlyIfIdle: a device that took over while we
   *  were away keeps it — then WE yield and pause, never double-play. */
  private async reclaimSeat() {
    try {
      await this.coord.takeOver(true);
      this.becomeCommandTarget();
      this.publish();
      console.log("[sync] reclaimed seat after clear — still playing here");
    } catch (e) {
      if (e === SEAT_TAKEN) console.log("[sync] seat taken while away — yielding");
      else console.log("[sync] reclaim failed", e);
      this.player.pause();
      this.onChange?.();
    }
  }

  /** App is quitting while we own the audio: stop, then hand the session
   *  back paused at the current position so the other devices don't stare at
   *  a phantom owner for LEASE_TTL_MS (sync-audit-5 S7). Bounded by the
   *  caller's timeout — best-effort. */
  async releaseForQuit() {
    if (this.coord.demo || this.coord.role !== "owner") return;
    this.player.pause();
    this.commands.stop();
    await this.coord.releaseSeat(this.snapshot());
  }

  // ── Remote → local ──────────────────────────────────────────────────────

  private handleRemote(s: SessionState, isEcho: boolean) {
    // Display + join-resync run on EVERY snapshot, echoes included — after a
    // relaunch the first frame is usually our own last write. Queue projection
    // skips echoes so the contract matches PlaybackSyncEngine.handleRemote
    // exactly (sync-audit-4 L20); benign here today because desktop's
    // player.queue is display-only (trackEnded reads coord.remote.queue), but
    // the two ends must not quietly disagree about what an echo means.
    this.maybeRequestStatus(s);
    if (s.playback.track && s.playback.dur > 0)
      this.knownDurMs.set(s.playback.track.id, s.playback.dur);
    // The owner asked for playback to move here (sync-audit-6, task 3).
    this.maybeAcceptTransfer(s);
    if (!isEcho) {
      this.ghostQueue = s.queue.filter(r => !resolve(r, this.library));
      this.player.queue = s.queue
        .map(r => resolve(r, this.library))
        .filter((t): t is LocalTrack => !!t);
    }
    this.onChange?.();
  }

  // Ask the current owner to re-publish once per distinct owner we observe.
  // Covers the join-mid-playback case: our first snapshot may be a cached or
  // long-stale frame, so we pull a fresh authoritative state (new anchor)
  // instead of trusting whatever the doc happened to hold when we attached.
  private syncedOwner: string | null = null;
  private maybeRequestStatus(s: SessionState) {
    const owner = s.ownerDeviceID;
    if (owner && !sameId(owner, DEVICE_ID) && owner !== this.syncedOwner) {
      this.syncedOwner = owner;
      this.commands.send({ t: "status" });
    }
  }

  // ── Transfer (owner asks the other device to take over) ─────────────────

  /** One claim per beacon: remembers the beacon it answered (by atMs), so a
   *  claim that failed — track not here, seat taken by another follower,
   *  offline — is not retried on every snapshot. */
  private answeredTransferAtMs: number | null = null;
  private transferClaimInFlight = false;

  private maybeAcceptTransfer(s: SessionState) {
    if (this.coord.demo || this.coord.role === "owner" || !this.coord.online) return;
    const h = s.handoff;
    if (!h || !transferPending(s, serverClock.nowMs)) return;
    if (this.answeredTransferAtMs === h.atMs || this.transferClaimInFlight) return;
    this.answeredTransferAtMs = h.atMs;
    // Not in this library ⇒ leave the beacon for a device that has it.
    if (s.playback.track && !resolve(s.playback.track, this.library)) return;
    this.transferClaimInFlight = true;
    void this.takeOverHere(s.playback.playing, h.by)
      .catch(e => console.log("[sync] transfer claim failed", e))
      .finally(() => { this.transferClaimInFlight = false; this.onChange?.(); });
  }

  /** Owner side of the button: post the beacon. The claiming device deposes
   *  us (audio pauses here through onDeposed, continues there). */
  async transferAway() {
    if (this.coord.role !== "owner") return;
    await this.coord.postTransfer();
  }

  /** Retract an unanswered transfer (UI timeout). */
  async cancelTransfer() { await this.coord.cancelTransfer(); }

  /** Duration to draw for the mirror — the published one, or the last known
   *  length of the same track while the owner's first publish says 0. */
  mirrorDurMs(): number { return knownDurationMs(this.coord.remote?.playback, this.knownDurMs); }
  /** Track id → last non-zero duration seen (mirror or our own element). */
  private knownDurMs = new Map<string, number>();

  // ── Controls: one call site, both roles (command-bus bridge) ───────────

  play()  { return this.route({ t: "play" }); }
  pause() { return this.route({ t: "pause" }); }
  next()  { return this.route({ t: "next" }); }
  prev()  { return this.route({ t: "prev" }); }
  seekMs(ms: number) { return this.route({ t: "seek", ms: Math.round(ms) }); }
  setLoop(on: boolean) { return this.route({ t: "loop", on }); }

  /** Non-idempotent commands (next/prev) get a short client-side rate-limit
   *  so a rapid double-click on a follower doesn't skip TWO tracks
   *  (sync-audit-3.md F12). Idempotent commands (play/pause/seek) unchanged. */
  private lastSkipAt = 0;
  private static readonly SKIP_DEBOUNCE_MS = 300;

  /** Fired when a follower's transport command couldn't be turned into an
   *  auto-takeover — nothing cached to resume, or the cached track failed to
   *  resolve locally. The UI surfaces this as a hint to pick a song. */
  onDeadOwnerCommand?: () => void;

  /** Returns false when the command was dropped. Twin of
   *  PlaybackSyncEngine.route. */
  private route(cmd: Command): boolean {
    if (this.coord.role === "owner") { this.applyLocal(cmd); return true; }
    // Only the owner drains the commands collection. With no live owner the
    // docs would pile up unread and the button would silently do nothing,
    // forever (sync-audit-4 B2) — claim the seat and replay the intent here
    // instead, same as a manual "Play Here" (2026-08 UX pass).
    if (!this.coord.demo && !this.hasLiveRemoteOwner()) {
      void this.autoTakeOver(cmd);
      return true;
    }
    if (cmd.t === "next" || cmd.t === "prev") {
      const now = Date.now();
      if (now - this.lastSkipAt < SyncEngine.SKIP_DEBOUNCE_MS) return false;
      this.lastSkipAt = now;
    }
    this.commands.send(cmd);
    return true;
  }

  /** No live owner ⇒ claim the seat and replay the intent locally instead of
   *  dropping it — twin of the manual "Play Here" flow (takeOverHere), just
   *  triggered implicitly by any transport press. No cached track means
   *  there is nothing to claim — surface the hint and let the user pick a
   *  song instead of taking over an empty session. */
  private async autoTakeOver(cmd: Command) {
    if (!this.coord.remote?.playback.track) { this.onDeadOwnerCommand?.(); return; }
    try {
      await this.takeOverHere(cmd.t === "play");
      if (cmd.t !== "play") this.applyLocal(cmd);
    } catch {
      this.onDeadOwnerCommand?.();
    }
  }

  private applyLocal(cmd: Command) {
    // Resync ping — answer with our authoritative state, no transport change.
    if (cmd.t === "status") { this.publish(); return; }
    switch (cmd.t) {
      case "play": this.player.resume(); break;
      case "pause": this.player.pause(); break;
      case "next": this.playHistory?.logger.willChange("next"); this.trackEnded(); break;
      case "prev": this.goPrevious(); break;
      case "seek": this.player.seekMs(cmd.ms); break;
      // Not a transport mutation — publish() below carries the new flag back
      // so the sender's button settles on our state.
      case "loop": this.player.loop = cmd.on; this.onChange?.(); break;
      case "playTrack": {
        // Remote device tapped a song — play it HERE (we own the audio).
        // Unresolvable ⇒ play nothing; the publish below re-asserts our
        // truth and corrects the sender's optimistic mirror.
        const local = resolve(cmd.ref, this.library);
        if (local) {
          this.pushHistory(this.player.current);
          this.applyCrop(local);
          this.player.play(local);
        }
        break;
      }
    }
    this.publish();
  }

  /** Twin of AudioPlayerManager.previous(): pop history and play it, re-queuing
   *  the current track at the front so forward nav returns to it. Empty history
   *  (or first track) falls back to restart, matching iOS. Owner-only; followers
   *  reach this by routing "prev" through the command bus. */
  private goPrevious() {
    if (this.coord.role !== "owner") return;
    const prev = this.history.pop();
    if (!prev) { this.player.seekMs(0); return; }
    this.playHistory?.logger.willChange("prev");
    const cur = this.player.current;
    if (cur) {
      const ref = toRef(cur);
      if (this.coord.demo) this.demoQueue(q => [ref, ...q]);
      else void this.queueSync.apply({ kind: "insert", ref, afterId: null },
        this.coord.remote?.queueVersion ?? 0);
    }
    this.applyCrop(prev);
    this.player.play(prev);
  }

  /** Owner playing the queue: CAS-pop heads; ghost heads are consumed and skipped. */
  private trackEnded() {
    if (this.coord.role !== "owner") return;
    // Loop: restart the same track instead of consuming the queue (also catches
    // the "next" command, matching iOS next()). publish() only re-anchors pos 0
    // for followers — same track ref, so no track change goes out.
    if (this.player.loop && this.player.current) {
      this.playHistory?.logger.loopWrap();
      this.player.seekMs(0);
      this.player.resume();
      this.publish();
      return;
    }
    const remoteQ = this.coord.remote?.queue ?? [];
    const basis = this.coord.remote?.queueVersion ?? 0;
    // Walk from the head: leading entries this device can't resolve are
    // consumed along with the first playable one, in a SINGLE all-or-nothing
    // CAS rather than N independent pops (a follower's insert mid-run used to
    // land between two of them). Twin of PlaybackSyncEngine.consumedHeadRun.
    const run: string[] = [];
    for (const head of remoteQ) {
      run.push(head.id);
      const local = resolve(head, this.library);
      if (!local) continue;                      // ghost — skipped locally too
      if (this.coord.demo) {
        const drop = new Set(run.map(id => id.toLowerCase()));
        this.demoQueue(q => q.filter(r => !drop.has(r.id.toLowerCase())));
      } else {
        void this.queueSync.apply({ kind: "consumeHeadRun", expected: run }, basis);
      }
      this.pushHistory(this.player.current);     // remember what we're leaving
      this.applyCrop(local);
      this.playHistory?.setCtx("queue");
      this.player.play(local);
      this.publish();
      return;
    }
    // Nothing playable left. Drain any all-ghost remainder so the queue doesn't
    // read as "N songs up next" that can never play here.
    if (run.length) {
      if (this.coord.demo) this.demoQueue(() => []);
      else void this.queueSync.apply({ kind: "consumeHeadRun", expected: run }, basis);
    }
    // Queue drained — playback stops, nothing wraps (live iOS: playlists ride
    // the shared queue, so a "playlist" simply drains like any queued songs).
    this.player.stop();
    this.publish();
  }

  /** Offline preview: queue lives in the in-memory session, no Firestore. */
  private demoQueue(mutate: (q: TrackRef[]) => TrackRef[]) {
    const s = this.coord.remote;
    if (!s) return;
    s.queue = mutate(s.queue);
    s.queueVersion += 1;
    this.onChange?.();
  }

  // ── Publish (owner truth) ───────────────────────────────────────────────

  private snapshot(): PlaybackState {
    const cur = this.player.current;
    // The element reports no length until metadata loads, which is AFTER the
    // publish that announces a track change. A track this device has played
    // before (⏮ always is) has a known length — publish that instead of 0 so
    // followers never draw a collapsed slider for a beat (sync-audit-6, task
    // 4). The durationchange republish still corrects any crop-window drift.
    let dur = Math.round(this.player.durMs);
    if (cur) {
      if (dur > 0) this.knownDurMs.set(cur.id, dur);
      else dur = this.knownDurMs.get(cur.id) ?? 0;
    }
    const pb: PlaybackState = {
      playing: this.player.playing,
      pos: Math.round(this.player.posMs),
      anchor: serverClock.nowMs,
      rate: this.player.rateX1000,
      dur,
      rev: 0,
      loop: this.player.loop,
    };
    const lid = this.playHistory?.logger.lid;
    if (lid) pb.lid = lid;
    if (cur) pb.track = toRef(cur);
    return pb;
  }

  publish() {
    if (this.coord.role === "owner") void this.coord.publishPlayback(this.snapshot());
  }

  // ── Local library playback: remote-first, takeover fallback ────────────

  /** The owner is ANOTHER device with a fresh lease — commands sent now will
   *  actually execute. Gate for remote-mode routing; a dead owner falls back
   *  to "play here" (takeover), since its commands would go nowhere. */
  hasLiveRemoteOwner(): boolean {
    return !this.coord.demo && this.coord.role !== "owner"
      && liveRemoteOwner(this.coord.remote, serverClock.nowMs);
  }

  /** Nothing is playing anywhere the session can reach — no owner, no track,
   *  or a dead owner. Queue-adds here start playback instead of parking. */
  private idle(): boolean {
    return sessionIdle(this.coord.remote, serverClock.nowMs);
  }

  /** Click a track while another device is playing → that device plays it;
   *  this one stays silent (pure remote). Otherwise play here (takeover). */
  async playLocal(t: LocalTrack, ctx: PlayCtx = "single") {
    if (this.hasLiveRemoteOwner()) {
      this.commands.send({ t: "playTrack", ref: toRef(t) });
      // Optimistic mirror — the command round-trips 0.7–2 s; show the chosen
      // track now. The owner's publish overwrites the whole playback blob.
      const pb = this.coord.remote!.playback;
      pb.track = toRef(t);
      pb.pos = 0;
      pb.anchor = serverClock.nowMs;
      pb.playing = true;
      this.onChange?.();
      return;
    }
    if (this.coord.role !== "owner") {
      await this.coord.takeOver();
      this.becomeCommandTarget();
    }
    this.applyCrop(t);
    this.playHistory?.setCtx(ctx);
    this.player.play(t);
    this.publish();
  }

  /** First tap of Play/Shuffle on a playlist — twin of queuePlaylist: append
   *  every track to the SHARED queue without interrupting whatever is playing
   *  (all devices see and can reorder it). Idle session → start the first
   *  track here and queue the rest. */
  async queueMany(ts: LocalTrack[]) {
    if (!ts.length) return;
    this.autoDisableLoop();
    let rest = ts;
    if (this.idle()) {
      await this.playLocal(ts[0], "queue");
      rest = ts.slice(1);
    }
    if (!rest.length) return;
    const refs = rest.map(toRef);
    if (this.coord.demo) { this.demoQueue(q => [...q, ...refs]); return; }
    void this.queueSync.apply({ kind: "append", refs },
      this.coord.remote?.queueVersion ?? 0);
  }

  /** Second tap ("Play now?") — twin of injectAtFrontOfQueue: pull these
   *  tracks out of wherever they sit in the queue, play the first here
   *  immediately, and park the rest at the queue head. */
  async injectAtFront(ts: LocalTrack[]) {
    if (!ts.length) return;
    this.autoDisableLoop();
    const refs = ts.slice(1).map(toRef);
    const removeIds = ts.map(t => t.id);
    if (this.coord.demo) {
      this.demoQueue(q => rebase({ kind: "injectFront", refs, removeIds }, q) ?? q);
    } else {
      void this.queueSync.apply({ kind: "injectFront", refs, removeIds },
        this.coord.remote?.queueVersion ?? 0);
    }
    this.pushHistory(this.player.current);   // iOS: current → previousQueue
    await this.playLocal(ts[0], "queue");
  }

  /** Play a queued track now — push current onto history (twin of iOS
   *  playFromQueue's previousQueue.append), drop it from the shared queue,
   *  and play it here. */
  async playFromQueue(t: LocalTrack, refId: string) {
    this.autoDisableLoop();
    this.pushHistory(this.player.current);
    this.queueRemove(refId);
    await this.playLocal(t, "queue");
  }

  /** Clear the shared queue — twin of clearQueueAndExitPlaylist() (history is
   *  kept, like iOS). Queue is session-shared, so any role may clear it. */
  clearQueue() {
    if (this.coord.demo) { this.demoQueue(() => []); return; }
    void this.queueSync.apply({ kind: "replaceAll", queue: [] },
      this.coord.remote?.queueVersion ?? 0);
  }

  /** Append to the shared queue (intent op — safe against concurrent edits).
   *  Twin of addToQueue: loop auto-disables, and an idle session starts
   *  playing immediately instead of parking the track. */
  queueLocal(t: LocalTrack) {
    this.autoDisableLoop();
    if (this.idle()) { void this.playLocal(t); return; }
    if (this.coord.demo) { this.demoQueue(q => [...q, toRef(t)]); return; }
    const remoteQ = this.coord.remote?.queue ?? [];
    const afterId = remoteQ.length ? remoteQ[remoteQ.length - 1].id : null;
    void this.queueSync.apply(
      { kind: "insert", ref: toRef(t), afterId },
      this.coord.remote?.queueVersion ?? 0);
  }

  queueRemove(id: string) {
    if (this.coord.demo) { this.demoQueue(q => q.filter(r => r.id !== id)); return; }
    void this.queueSync.apply(
      { kind: "remove", id }, this.coord.remote?.queueVersion ?? 0);
  }

  /** Drag-to-reorder: place `id` after `afterId` (null = front). */
  queueMove(id: string, afterId: string | null) {
    if (this.coord.demo) {
      this.demoQueue(q => rebase({ kind: "move", id, afterId }, q) ?? q);
      return;
    }
    void this.queueSync.apply(
      { kind: "move", id, afterId }, this.coord.remote?.queueVersion ?? 0);
  }

  // ── Handover ────────────────────────────────────────────────────────────

  /** "Play Here": refuse before the epoch bump if the track is a ghost here.
   *  `forcePlay` = Bluetooth handoff: the old owner paused when its headphones
   *  dropped, so the session reads "paused" — but the intent is continuation. */
  async takeOverHere(forcePlay = false, requireHandoffFrom?: string) {
    const pb = this.coord.remote?.playback;
    if (pb?.track && !resolve(pb.track, this.library))
      throw new Error(`“${pb.track.name}” is not in this device's library`);

    const pre = await this.coord.takeOver(false, requireHandoffFrom);
    const prePb = pre.playback;
    const posMs = positionAt(prePb, serverClock.nowMs);

    if (prePb.track) {
      const local = resolve(prePb.track, this.library)!;
      this.player.queue = pre.queue
        .map(r => resolve(r, this.library))
        .filter((t): t is LocalTrack => !!t);
      this.applyCrop(local);
      // Same listen continues here (spec §2.4): adopt the owner's listen id.
      this.playHistory?.adoptNext(prePb.lid);
      this.playHistory?.setCtx("queue");
      this.player.play(local, posMs, !(prePb.playing || forcePlay));
    }
    this.becomeCommandTarget();
    this.publish();
  }

  // ── Mirror helpers ──────────────────────────────────────────────────────

  // Display slew — every fresh anchor moves raw extrapolation by up to
  // ±500 ms; jumping the shown position each snapshot reads as stutter.
  // Errors ≤ SNAP_MS converge via rate warp (≤ ±MAX_WARP, aimed at ~CONVERGE_MS);
  // beyond that (seek/track change) or on pause, snap.
  private static readonly SNAP_MS = 750;
  private static readonly MAX_WARP = 0.04;
  private static readonly CONVERGE_MS = 2_000;
  private disp: { pos: number; at: number; trackId: string | null } | null = null;

  mirrorPositionMs(): number {
    const pb = this.coord.remote?.playback;
    if (!pb) { this.disp = null; return 0; }
    const target = positionAt(pb, serverClock.nowMs);
    const now = Date.now();
    const trackId = pb.track?.id ?? null;
    const d = this.disp;
    if (!pb.playing || !d || d.trackId !== trackId
        || Math.abs(target - d.pos) > SyncEngine.SNAP_MS) {
      this.disp = { pos: target, at: now, trackId };
      return target;
    }
    // Advance displayed at session rate, warped toward the target.
    const dt = now - d.at;
    const ideal = d.pos + (dt * pb.rate) / 1000;
    const err = target - ideal;
    const warp = Math.max(-SyncEngine.MAX_WARP,
      Math.min(SyncEngine.MAX_WARP, err / SyncEngine.CONVERGE_MS));
    const pos = ideal + dt * warp;
    this.disp = { pos, at: now, trackId };
    return pos;
  }

  isGhost(ref: TrackRef): boolean {
    return this.ghostQueue.some(g => sameId(g.id, ref.id));
  }
}
