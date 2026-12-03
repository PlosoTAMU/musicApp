// Listening history — desktop glue around the pure PlayLogger (playLog.ts):
// the journal file (userData/plays.jsonl), Firestore upload to
// users/{uid}/plays/{YYYY-MM}, and the history settings in
// users/{uid}/meta/settings. Twin of musicApp/PlayHistory.swift. Spec §2.5.
import * as fs from "fs";
import * as path from "path";
import { Firestore, doc, getDocFromServer, onSnapshot, increment, runTransaction, Unsubscribe } from "firebase/firestore";
import { PlayLogger, BYTES_PER_DOC, REPROBE_EVERY, byteEstimate, JournalOp, Segment, PlayCtx, FxSetting, replayJournal, segId, monthKey,
  playsDocId, PLAYS_PER_DOC } from "./playLog";
import { DEVICE_ID } from "./protocol";
import { serverClock } from "./serverClock";

const SETTINGS_KEY = "pulsor.history.settings.v1";
const HOMES_KEY = "pulsor.history.homeOf.v1";
const COMPACT_BYTES = 1_000_000;

export interface HistorySettings { history: boolean; fxLog: boolean; recapTz: string | null; clearedAt: number }

/** Song key: YouTube id, else "u:" + library id (spec §2.2). */
export const songKey = (t: { id: string; yt?: string }) => t.yt ? t.yt : `u:${t.id.toLowerCase()}`;

export class PlayHistory {
  readonly logger: PlayLogger;
  settings: HistorySettings;
  private file: string | null = null;
  private early: string[] = [];          // ops written before the path is known
  private bytes = 0;
  private queue: Segment[] = [];
  private uploading = false;
  private uid = "";
  private parts = new Map<string, { part: number; n: number; b: number }>();   // month → doc with room
  private unsub?: Unsubscribe;

  constructor(private db: Firestore, userDataDir: Promise<string>) {
    this.settings = { history: true, fxLog: true, recapTz: null, clearedAt: 0,
      ...JSON.parse(localStorage.getItem(SETTINGS_KEY) ?? "{}") };
    this.logger = new PlayLogger({
      dev: "desktop", did: DEVICE_ID.slice(0, 8),
      now: () => performance.now(),
      utc: () => ({ t: serverClock.nowMs, tq: serverClock.isSynced ? 1 : 0 }),
      zone: t => ({ tz: Intl.DateTimeFormat().resolvedOptions().timeZone,
                    z: -new Date(t).getTimezoneOffset() }),
      newId: () => crypto.randomUUID(),
      enabled: () => this.settings.history,
      fxLog: () => this.settings.fxLog,
      write: op => this.write(op),
    });
    setInterval(() => this.logger.tick(), 1000);
    addEventListener("beforeunload", () => this.logger.checkpoint());
    void userDataDir.then(dir => this.openJournal(path.join(dir, "plays.jsonl")))
      .catch(e => console.log("[history] no journal:", e));
  }

  /** Replay the journal (crash recovery), compact it, queue unsent segments. */
  private openJournal(file: string) {
    let lines: string[] = [];
    try { lines = fs.readFileSync(file, "utf8").split("\n"); } catch { /* first run */ }
    const r = replayJournal([...lines, ...this.early]);
    this.early = [];
    const text = r.lines.length ? r.lines.join("\n") + "\n" : "";
    fs.writeFileSync(file, text);
    this.file = file;
    this.bytes = Buffer.byteLength(text);
    this.queue.push(...r.pending);
    void this.pump();
  }

  private append(line: string) {
    if (!this.file) { this.early.push(line); return; }
    fs.appendFileSync(this.file, line + "\n");
    this.bytes += Buffer.byteLength(line) + 1;
    if (this.bytes > COMPACT_BYTES) this.compact();
  }

  private compact() {
    if (!this.file) return;
    const r = replayJournal(fs.readFileSync(this.file, "utf8").split("\n"));
    // The open segment's checkpoint becomes a "crash" close line here; its
    // real close, appended later, replaces it on the next replay.
    const text = r.lines.join("\n") + (r.lines.length ? "\n" : "");
    fs.writeFileSync(this.file, text);
    this.bytes = Buffer.byteLength(text);
  }

  private write(op: JournalOp) {
    this.append(JSON.stringify(op));
    // Remember which home a play belongs to from its first checkpoint (so a
    // crash-recovered one knows too): after "Forget home" and joining another,
    // it must not upload there. Signed-out plays go to the next home.
    if ((op.op === "close" || op.op === "cp") && this.uid && !this.homeOf[segId(op.seg)]) {
      this.homeOf[segId(op.seg)] = this.uid; this.saveHomes();
    }
    if (op.op === "close") { this.queue.push(op.seg); void this.pump(); }
  }

  private homeOf: Record<string, string> = (() => {
    try { return JSON.parse(localStorage.getItem(HOMES_KEY) ?? "{}"); } catch { return {}; }
  })();
  private saveHomes() { localStorage.setItem(HOMES_KEY, JSON.stringify(this.homeOf)); }

  /** Signed in: start uploading and follow the history settings. */
  attach(uid: string) {
    this.unsub?.();
    this.uid = uid;
    this.parts.clear();
    // Hold uploads until this account's settings arrive: a "Delete history"
    // made elsewhere while offline must drop what is queued here first.
    this.settingsReady = false;
    // Metadata changes too: when the cached settings already match the server,
    // the cache-to-server switch changes only metadata, and without this the
    // listener never confirms (uploads stall).
    this.unsub = onSnapshot(doc(this.db, "users", uid, "meta", "settings"), { includeMetadataChanges: true }, snap => {
      const d = snap.data() ?? {};
      this.settings = {
        // A field the home's doc doesn't have keeps this device's choice.
        history: typeof d.history === "boolean" ? d.history : this.settings.history,
        fxLog: typeof d.fxLog === "boolean" ? d.fxLog : this.settings.fxLog,
        recapTz: typeof d.recapTz === "string" ? d.recapTz : this.settings.recapTz,
        clearedAt: typeof d.historyClearedAt === "number" ? d.historyClearedAt : 0,
      };
      localStorage.setItem(SETTINGS_KEY, JSON.stringify(this.settings));
      if (!this.settings.history) this.logger.stop("stop");
      this.logger.fxLogChanged();
      // Only a server-confirmed snapshot: a cached one may predate a "Delete
      // history" made on another device.
      if (!snap.metadata.fromCache) this.settingsReady = true;
      void this.pump();
    }, () => {});
  }

  private settingsReady = false;

  /** "Forget home": the listen in progress ends here, in this home. */
  detach() { this.logger.stop("stop"); this.unsub?.(); this.unsub = undefined; this.uid = ""; }

  private mine(s: Segment) { const h = this.homeOf[segId(s)]; return !h || h === this.uid; }

  /** Upload queued segments one at a time; stops on the first failure and
   *  retries at the next close or attach. Same key twice = same value. */
  private async pump() {
    if (this.uploading || !this.uid || !this.settingsReady) return;
    this.uploading = true;
    try {
      while (this.queue.length && this.uid) {
        const seg = this.queue[0];
        const home = this.homeOf[segId(seg)];
        // Written before "Delete history" on another device, or made in
        // another home (since forgotten): drop it.
        if (seg.t >= this.settings.clearedAt && (!home || home === this.uid)) await this.upload(seg);
        if (home) { delete this.homeOf[segId(seg)]; this.saveHomes(); }
        // By id: clearLocal() may have emptied the queue during the await.
        const i = this.queue.findIndex(q => segId(q) === segId(seg));
        if (i >= 0) this.queue.splice(i, 1);
        this.append(JSON.stringify({ op: "sent", id: segId(seg) }));
      }
    } catch (e) {
      console.log("[history] upload paused:", e);
    } finally { this.uploading = false; }
  }

  private async upload(seg: Segment) {
    const uid = this.uid;   // fixed for this segment: a sign-out mid-upload must not redirect it
    const month = monthKey(seg.t);
    let at = this.parts.get(month);
    if (!at) {
      at = { part: 0, n: 0, b: 0 };
      for (;;) {   // first doc of the month with room (`n` segments, `b` bytes), from the server
        const snap = await getDocFromServer(doc(this.db, "users", uid, "plays", playsDocId(month, at.part)));
        if (this.uid !== uid) throw new Error("account changed");
        const d = snap.exists() ? snap.data() : {};
        at.n = Number(d.n ?? 0);
        // Segments but no `b`: predates byte counting, size unknown, never add to it.
        at.b = d.b != null ? Number(d.b) : at.n > 0 ? BYTES_PER_DOC : 0;
        if (at.n < PLAYS_PER_DOC && at.b < BYTES_PER_DOC) break;
        at.part++;
      }
    }
    const part = at.part;
    const id = segId(seg);
    const size = byteEstimate(id, seg);
    const ref = doc(this.db, "users", uid, "plays", playsDocId(month, part));
    const settingsRef = doc(this.db, "users", uid, "meta", "settings");
    // In a transaction that reads the home's "Delete history" cut: a play from
    // before it can't land after the delete pruned its month (it is dropped
    // instead). Never queued offline: a failure is retried at the next close,
    // attach or settings snapshot (which a reconnect brings).
    const wrote = await runTransaction(this.db, async tx => {
      const cut = Number((await tx.get(settingsRef)).data()?.historyClearedAt ?? 0);
      if (seg.t < cut) return false;
      tx.set(ref, { e: { [id]: seg }, n: increment(1), b: increment(size) }, { merge: true });
      return true;
    });
    if (!wrote || this.uid !== uid) return;   // counts belong to the home written to
    at.n++; at.b += size;
    if (at.n >= PLAYS_PER_DOC || at.b >= BYTES_PER_DOC) at = { part: at.part + 1, n: 0, b: 0 };
    // The phone writes to the same doc and these counts only see our own
    // writes: re-read the doc's server `n` and `b` every 50 writes.
    if (at.n % REPROBE_EVERY === 0) this.parts.delete(month); else this.parts.set(month, at);
  }

  /** Apply history settings here at once (signed out there is no snapshot
   *  to bring them back). */
  applyLocal(f: { history?: boolean; fxLog?: boolean; recapTz?: string | null; clearedAt?: number }) {
    this.settings = { ...this.settings, ...f };
    localStorage.setItem(SETTINGS_KEY, JSON.stringify(this.settings));
    if (!this.settings.history) this.logger.stop("stop");
    this.logger.fxLogChanged();
  }

  /** Closed segments not uploaded yet (Stats shows them right away). */
  pendingSegments(): Segment[] { return this.queue.filter(s => this.mine(s)); }

  /** "Delete history": forget the local journal and every unsent play from
   *  before `cut` (plays made after it stay; no cut: everything). */
  clearLocal(cut = Infinity) {
    // A listen started before the cut ends here; one started after it keeps
    // recording (its next checkpoint re-journals it).
    const t = this.logger.openStart;
    if (t !== null && t < cut) this.logger.stop();
    this.queue = this.queue.filter(s => s.t >= cut);
    const kept = new Set(this.queue.map(segId));
    this.homeOf = Object.fromEntries(Object.entries(this.homeOf).filter(([id]) => kept.has(id))); this.saveHomes();
    const text = this.queue.map(seg => JSON.stringify({ op: "close", seg }) + "\n").join("");
    if (this.file) { fs.writeFileSync(this.file, text); this.bytes = Buffer.byteLength(text); }
    this.logger.rejournal();   // a post-cut listen still recording
  }

  /** Signed-in uid ("" when not connected). */
  get account(): string { return this.uid; }

  // ── Player events (engine.ts / ui.ts) ───────────────────────────────────
  private adopt: string | null = null;
  private ctx: PlayCtx = "single";

  /** The next start continues this listen id (takeover of the same track). */
  adoptNext(lid: string | null | undefined) { this.adopt = lid ?? null; }
  setCtx(ctx: PlayCtx) { this.ctx = ctx; }

  trackStarted(t: { id: string; yt?: string }, durMs: number, playing: boolean) {
    const adopt = this.adopt;
    this.adopt = null;
    this.logger.start({ k: songKey(t), dur: Math.round(durMs), ctx: this.ctx }, { adoptLid: adopt, playing });
    this.ctx = "single";
  }

  setFx(f: FxSetting | null) { this.logger.setFx(f); }
}
