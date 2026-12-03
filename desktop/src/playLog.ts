// Listening history — the pure core. Twin of musicApp/PlayLog.swift; both
// replay the scripts in musicAppTests/Fixtures/playlog-scripts.json and must
// produce the same journal ops (spec §2). No I/O here: the clock, ids, time
// zone and the journal writer are injected, so Node tests drive it fully.

export type EndReason = "done" | "next" | "prev" | "stop" | "handoff" | "pause" | "crash";
export type PlayCtx = "pl" | "queue" | "single";

/** Effect setting in stored units: speed ×1000, pitch cents, bass dB ×10, reverb %. */
export interface FxSetting { s: number; p: number; b: number; r: number }
export interface FxBucket extends FxSetting { ms: number }

export interface Segment {
  v: 1;
  lid: string;
  dev: "ios" | "desktop";
  did: string;
  seq: number;
  k: string;
  t: number;
  tq: 0 | 1;
  tz: string;
  z: number;
  wall: number;
  media: number;
  dur: number;
  end?: EndReason;     // absent on checkpoints
  ctx: PlayCtx;
  fx: FxBucket[];
}

export type JournalOp =
  | { op: "cp"; seg: Segment }
  | { op: "close"; seg: Segment }
  | { op: "sent"; id: string };

export const segId = (s: Pick<Segment, "lid" | "did" | "seq">) => `${s.lid}_${s.did}_${s.seq}`;

/** Spec constants. */
export const MIN_WALL = 1000;            // shorter segments are not logged
export const CHECKPOINT_MS = 10_000;     // cp every 10 s of playing
export const LONG_PAUSE_MS = 30 * 60_000;
export const MAX_FX = 8;

/** App effect state → the setting in force (null = default sound). */
export function fxFrom(x: { speed: number; pitch: number; bass: number; reverb: number; bypass: boolean }): FxSetting | null {
  if (x.bypass) return null;
  const f = { s: Math.round(x.speed * 1000), p: Math.round(x.pitch * 100),
              b: Math.round(x.bass * 10), r: Math.round(x.reverb) };
  return f.s === 1000 && f.p === 0 && f.b === 0 && f.r === 0 ? null : f;
}

const near = (a: FxSetting, b: FxSetting) =>
  Math.abs(a.s - b.s) <= 10 && Math.abs(a.p - b.p) <= 10 && Math.abs(a.b - b.b) <= 5 && Math.abs(a.r - b.r) <= 2;

/** Add `ms` at setting `f` to the bucket list (in place): first bucket within
 *  jitter, else a new one; past MAX_FX the two smallest merge into the
 *  larger of the two. */
export function addFx(list: FxBucket[], f: FxSetting, ms: number) {
  if (ms <= 0) return;
  const hit = list.find(x => near(x, f));
  if (hit) { hit.ms += ms; return; }
  list.push({ ...f, ms });
  if (list.length > MAX_FX) {
    let a = 0, b = 1;   // indices of the two smallest, a ≤ b by ms (ties: earlier first)
    if (list[b].ms < list[a].ms) [a, b] = [b, a];
    for (let i = 2; i < list.length; i++) {
      if (list[i].ms < list[a].ms) { b = a; a = i; }
      else if (list[i].ms < list[b].ms) b = i;
    }
    list[b].ms += list[a].ms;
    list.splice(a, 1);
  }
}

/** One segment being recorded. `now` is a monotonic clock in ms. */
export class PlaySession {
  wall = 0;
  media = 0;
  fx: FxBucket[] = [];
  playing = false;
  pausedAt: number | null = null;     // monotonic ms when the pause began
  private last: number;
  private cur: FxSetting | null;

  constructor(readonly head: Omit<Segment, "wall" | "media" | "fx" | "end">,
              now: number, fx: FxSetting | null, private logFx: boolean) {
    this.last = now; this.cur = fx; this.pausedAt = now;
  }

  private advance(now: number) {
    const dt = Math.max(0, now - this.last);
    this.last = now;
    if (!this.playing || dt === 0) return;
    this.wall += dt;
    this.media += dt * ((this.cur?.s ?? 1000) / 1000);
    if (this.cur && this.logFx) addFx(this.fx, this.cur, dt);
  }

  setPlaying(p: boolean, now: number) {
    this.advance(now);
    if (p === this.playing) return;
    this.playing = p;
    this.pausedAt = p ? null : now;
  }

  setFx(f: FxSetting | null, now: number) { this.advance(now); this.cur = f; }

  /** "Log effects" switched mid-listen: applies from now on. */
  setLogFx(on: boolean, now: number) { this.advance(now); this.logFx = on; }

  snapshot(now: number): Segment {
    this.advance(now);
    return { ...this.head, wall: Math.round(this.wall), media: Math.round(this.media),
             fx: this.fx.map(x => ({ ...x, ms: Math.round(x.ms) })) };
  }

  close(end: EndReason, now: number): Segment { return { ...this.snapshot(now), end }; }
}

export interface PlayLogDeps {
  dev: "ios" | "desktop";
  did: string;                         // first 8 chars of the device id
  now(): number;                       // monotonic ms
  utc(): { t: number; tq: 0 | 1 };     // ServerClock
  zone(t: number): { tz: string; z: number };
  newId(): string;
  enabled(): boolean;                  // settings.history
  fxLog(): boolean;                    // settings.fxLog
  write(op: JournalOp): void;
}

export interface TrackInfo { k: string; dur: number; ctx: PlayCtx }

/** The per-app logger (spec §2.3 event table). Platform glue forwards player
 *  events; everything else happens here. */
export class PlayLogger {
  private s: PlaySession | null = null;
  private track: TrackInfo | null = null;
  private pending: EndReason | null = null;
  private fx: FxSetting | null = null;
  private lastCp = 0;
  private seqs = new Map<string, number>();   // lid → next seq on this device

  constructor(private d: PlayLogDeps) {}

  /** The listen id the owner publishes in PlaybackState (spec §2.4). */
  get lid(): string | null { return this.s?.head.lid ?? null; }
  /** The journal was rewritten without the open listen: write its checkpoint
   *  again now (it may stay paused, with no tick to do it). */
  rejournal() {
    if (!this.s) return;
    const seg = this.s.snapshot(this.d.now());
    if (seg.wall >= MIN_WALL) { this.lastCp = seg.wall; this.d.write({ op: "cp", seg }); }
  }

  /** Start (UTC ms) of the listen being recorded, if any. */
  get openStart(): number | null { return this.s?.head.t ?? null; }

  /** The next track start ends the current listen with this reason. */
  willChange(reason: "done" | "next" | "prev") { this.pending = reason; }

  /** A track begins (any cause). `adoptLid`: the lid a takeover inherited. */
  start(track: TrackInfo, opts: { adoptLid?: string | null; playing?: boolean } = {}) {
    this.closeCurrent(this.pending ?? "next");
    this.track = track;
    this.open(opts.adoptLid ?? null);
    if (opts.playing ?? true) this.setPlaying(true);
  }

  setPlaying(p: boolean) {
    const s = this.s;
    if (!s) return;
    const now = this.d.now();
    if (p && s.pausedAt !== null && s.wall > 0 && now - s.pausedAt >= LONG_PAUSE_MS) {
      // Resuming after 30 min is a new listen of the same track.
      this.closeCurrent("pause");
      this.open(null);
    }
    this.s?.setPlaying(p, now);
    if (!p) this.checkpoint();
  }

  /** Settings changed: "Log effects" applies to the listen in progress. */
  fxLogChanged() { this.s?.setLogFx(this.d.fxLog(), this.d.now()); }

  setFx(f: FxSetting | null) {
    this.fx = f;
    this.s?.setFx(f, this.d.now());
  }

  /** The track length became known after the start (desktop: metadata
   *  loads after play()). Only fills a missing value. */
  setDur(ms: number) {
    if (this.s && !this.s.head.dur && ms > 0) this.s.head.dur = Math.round(ms);
  }

  /** Stop, queue end, losing the seat. A song that just finished (pending
   *  "done", e.g. the queue ran out) still ends "done". */
  stop(end: "stop" | "handoff" = "stop") {
    this.closeCurrent(end === "stop" ? (this.pending ?? "stop") : end);
    this.track = null;
  }

  /** Repeat-one wrapped to the start: a new listen of the same track. */
  loopWrap() {
    if (!this.track) return;
    this.closeCurrent("done");
    this.open(null);
    this.s?.setPlaying(true, this.d.now());
  }

  /** Call every second or so; writes a checkpoint per 10 s of playing. */
  tick() {
    const s = this.s;
    if (!s || !s.playing) return;
    const seg = s.snapshot(this.d.now());
    if (seg.wall - this.lastCp >= CHECKPOINT_MS) { this.lastCp = seg.wall; this.d.write({ op: "cp", seg }); }
  }

  /** App backgrounded / terminating: write where we are. */
  checkpoint() {
    const s = this.s;
    if (!s) return;
    const seg = s.snapshot(this.d.now());
    if (seg.wall >= MIN_WALL && seg.wall !== this.lastCp) { this.lastCp = seg.wall; this.d.write({ op: "cp", seg }); }
  }

  private open(adopt: string | null) {
    this.pending = null;
    this.lastCp = 0;
    if (!this.track || !this.d.enabled()) { this.s = null; return; }
    const lid = adopt ?? this.d.newId();
    const seq = this.seqs.get(lid) ?? 0;
    this.seqs.set(lid, seq + 1);
    const { t, tq } = this.d.utc();
    const { tz, z } = this.d.zone(t);
    this.s = new PlaySession({ v: 1, lid, dev: this.d.dev, did: this.d.did, seq, k: this.track.k, t, tq, tz, z,
      dur: this.track.dur, ctx: this.track.ctx }, this.d.now(), this.fx, this.d.fxLog());
  }

  private closeCurrent(end: EndReason) {
    const s = this.s;
    this.s = null;
    this.pending = null;
    if (!s) return;
    const seg = s.close(end, this.d.now());
    if (seg.wall >= MIN_WALL) this.d.write({ op: "close", seg });
  }
}

/** Launch: read the journal back. Segments with a checkpoint but no close
 *  become `crash` segments; every closed, unsent segment is returned for
 *  upload, and `lines` is the compacted journal (one close line each). */
export function replayJournal(lines: string[]): { pending: Segment[]; lines: string[] } {
  const cp = new Map<string, Segment>(), closed = new Map<string, Segment>(), sent = new Set<string>();
  for (const line of lines) {
    if (!line.trim()) continue;
    let o: JournalOp;
    try { o = JSON.parse(line); } catch { continue; }   // torn last line after a crash
    if (o.op === "sent") sent.add(o.id);
    else if (o.op === "cp" && o.seg) cp.set(segId(o.seg), o.seg);
    else if (o.op === "close" && o.seg) closed.set(segId(o.seg), o.seg);
  }
  for (const [id, seg] of cp)
    if (!closed.has(id) && seg.wall >= MIN_WALL) closed.set(id, { ...seg, end: "crash" });
  const pending = [...closed.entries()].filter(([id]) => !sent.has(id)).map(([, s]) => s);
  return { pending, lines: pending.map(seg => JSON.stringify({ op: "close", seg })) };
}

/** Firestore doc for a segment: UTC month of `t`, with a size suffix. */
export function monthKey(t: number): string {
  const d = new Date(t);
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, "0")}`;
}
export const PLAYS_PER_DOC = 2800;
/** Spec §2.5: a month doc rolls over at 700 KB. Docs carry `b`, a running byte
 *  estimate (server increments, so every device sees the total). */
export const BYTES_PER_DOC = 700_000;
export const REPROBE_EVERY = 50;
/** Bytes a segment adds to its doc: JSON + map key + per-field slack. */
export const byteEstimate = (id: string, seg: unknown) => new TextEncoder().encode(JSON.stringify(seg)).length + id.length + 64;
export const playsDocId = (month: string, part: number) => part === 0 ? month : `${month}-${part + 1}`;
