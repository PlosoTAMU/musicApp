// Windows-side local playback + library. Replaces AudioPlayerManager for this
// client: HTMLAudioElement (Electron's Chromium ships AAC/MP3/Opus decoders).
// Library = user-picked folder, scanned recursively; identity resolution mirrors
// LibraryTrackResolver in Swift: id → yt → name+folder → name.
import * as fs from "fs";
import * as path from "path";
import * as crypto from "crypto";
import { pathToFileURL } from "url";
import { TrackRef, sameId, nameKey } from "./protocol";
import { byName } from "./listOps";

export interface LocalTrack {
  id: string;          // deterministic UUID from absolute path (stable across scans)
  name: string;        // filename sans extension — the cross-device match key
  folder: string;      // parent dir name
  yt?: string;         // "[<11-char id>]" filename convention when present
  path: string;
}

const AUDIO_EXT = new Set([".mp3", ".m4a", ".aac", ".opus", ".ogg", ".webm", ".wav", ".flac"]);

/** Deterministic UUID-v4-shaped id from a path — same file, same id, every scan. */
function pathId(p: string): string {
  const h = crypto.createHash("sha1").update(p.toLowerCase()).digest("hex");
  return (
    `${h.slice(0, 8)}-${h.slice(8, 12)}-4${h.slice(13, 16)}-` +
    `${((parseInt(h[16], 16) & 0x3) | 0x8).toString(16)}${h.slice(17, 20)}-${h.slice(20, 32)}`
  ).toUpperCase();
}

function ytFromName(base: string): string | undefined {
  const m = /\[([A-Za-z0-9_-]{11})\]/.exec(base);
  return m?.[1];
}

/** Replicated files carry a trailing " [videoId]" tag — strip it from the
 *  display/match name so it matches the mobile side's original title. */
const stripTag = (base: string) =>
  base.replace(/\s*\[[A-Za-z0-9_-]{11}\]\s*$/, "").trim();

/** Cross-device name comparison — the shared letters-and-digits key (see
 *  protocol.ts nameKey). "What? Song", "What_ Song" and "what song" are one
 *  key; so are iOS's neutralized "Song Name" and the on-disk "Song_Name". */
const norm = nameKey;

export function scanLibrary(root: string): LocalTrack[] {
  const out: LocalTrack[] = [];
  const walk = (dir: string) => {
    let entries: fs.Dirent[];
    try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      const full = path.join(dir, e.name);
      if (e.isDirectory()) walk(full);
      else if (AUDIO_EXT.has(path.extname(e.name).toLowerCase())) {
        const base = path.basename(e.name, path.extname(e.name));
        out.push({
          id: pathId(full), name: stripTag(base), folder: path.basename(dir),
          yt: ytFromName(base), path: full,
        });
      }
    }
  };
  walk(root);
  return out.sort(byName); // case-insensitive, like the iOS library
}

export function resolve(ref: TrackRef, lib: LocalTrack[]): LocalTrack | undefined {
  return (
    lib.find(t => sameId(t.id, ref.id)) ??
    (ref.yt ? lib.find(t => t.yt === ref.yt) : undefined) ??
    lib.find(t => t.name === ref.name && t.folder === ref.folder) ??
    lib.find(t => t.name === ref.name) ??
    // Empty key (no letters/digits in the name) would match every such track.
    (norm(ref.name) ? lib.find(t => norm(t.name) === norm(ref.name)) : undefined)
  );
}

export { norm };

/** A held track's entry in a fresh scan: same id (unchanged path), else the
 *  path it was just renamed to here, else its yt tag (renamed/moved on disk
 *  or by sync). Undefined = gone. Pure — Node-tested. */
export function relocate(t: LocalTrack, lib: LocalTrack[], moved?: Map<string, string>): LocalTrack | undefined {
  const p = moved?.get(t.path);
  return lib.find(x => x.id === t.id)
    ?? (p ? lib.find(x => x.path === p) : undefined)
    ?? (t.yt ? lib.find(x => x.yt === t.yt) : undefined);
}

export const toRef = (t: LocalTrack): TrackRef =>
  t.yt ? { id: t.id, name: t.name, folder: t.folder, yt: t.yt }
       : { id: t.id, name: t.name, folder: t.folder };

export class LocalPlayer {
  private el = new Audio();
  current?: LocalTrack;
  queue: LocalTrack[] = [];
  /** Repeat the current track at end-of-track — local-only, like iOS
   *  isLoopEnabled (neither side syncs it). Honored in engine.trackEnded. */
  loop = false;
  onEnded?: () => void;
  onChange?: () => void;
  /** Fires when the element learns (or refines) the track length — the engine
   *  republishes so followers get a real `dur` instead of the 0 the first
   *  publish carried (metadata isn't loaded yet when play() returns). */
  onDuration?: () => void;
  /** Fires whenever play() starts a track — ui.ts restores per-track fx here
   *  (twin of iOS applyTrackSettings being called from play(_:)). */
  onTrack?: (t: LocalTrack) => void;
  /** Listening history (engine → PlayHistory): a track began, audio started
   *  or paused, playback stopped. */
  onStart?: (t: LocalTrack, startPaused: boolean) => void;
  onPlayState?: (playing: boolean) => void;
  onStop?: () => void;

  // Crop window (metadata — the file is untouched). All public positions are
  // crop-relative: 0 == cropStart, durMs == cropEnd - cropStart. This matches
  // what iOS publishes for cropped tracks (protocol dur = "cropped length").
  private cropStartMs = 0;
  private cropEndMs?: number;
  private endFired = false;

  // Twin of iOS lastPausedAt/autoRestartThreshold: a resume after a long pause
  // restarts the track from the top instead of picking up mid-song. Owner-local
  // (only the device with the real element pauses/resumes here).
  private lastPausedAt: number | null = null;
  private static readonly AUTO_RESTART_MS = 60_000;

  setCrop(startMs?: number, endMs?: number) {
    this.cropStartMs = startMs ?? 0;
    this.cropEndMs = endMs;
    this.endFired = false;
  }

  constructor() {
    // "auto" so a paused handover still buffers + honors the queued seek —
    // assigning src already triggers an implicit load().
    this.el.preload = "auto";
    this.el.addEventListener("ended", () => this.onEnded?.());
    this.el.addEventListener("play", () => { this.onPlayState?.(true); this.onChange?.(); });
    this.el.addEventListener("pause", () => { this.onPlayState?.(false); this.onChange?.(); });
    this.el.addEventListener("durationchange", () => { this.onChange?.(); this.onDuration?.(); });
    this.el.addEventListener("timeupdate", () => {
      if (this.cropEndMs !== undefined && this.current && !this.endFired
          && this.el.currentTime * 1000 >= this.cropEndMs) {
        this.endFired = true;
        this.onEnded?.();
      }
    });
  }

  /** Exposed for the Web Audio analyser tap (BeatFeed) — read-only use. */
  get element(): HTMLAudioElement { return this.el; }

  get playing() { return !!this.current && !this.el.paused; }
  get posMs() { return Math.max(0, this.el.currentTime * 1000 - this.cropStartMs); }
  get durMs() {
    const raw = Number.isFinite(this.el.duration) ? this.el.duration * 1000 : 0;
    if (!raw) return 0;
    return Math.max(0, Math.min(this.cropEndMs ?? raw, raw) - this.cropStartMs);
  }
  get rateX1000() { return Math.round(this.el.playbackRate * 1000); }

  /** Handover-capable entry point — twin of play(_:at:startPaused:).
   *  NOTE: no explicit load() here — load() resets the element and would
   *  discard the queued pre-metadata seek, so paused handovers landed at 0:00. */
  play(t: LocalTrack, atMs = 0, startPaused = false) {
    this.current = t;
    this.onTrack?.(t);
    this.onStart?.(t, startPaused);
    this.endFired = false;
    this.lastPausedAt = null;   // fresh track — no stale pause timer
    this.el.src = pathToFileURL(t.path).href;  // implicit load()
    this.el.currentTime = (atMs + this.cropStartMs) / 1000;  // crop-relative → absolute
    if (!startPaused) void this.el.play().catch(e => console.log("[player] play failed:", e));
    this.onChange?.();
  }

  /** Same song, fresh library entry (rescan / rename / move). A new path
   *  means the file was renamed under the element: swap src and carry the
   *  position + play state over — the old file:// URL can't serve seeks past
   *  what's buffered (verified on Windows Electron 41: playback stalls). */
  rebind(t: LocalTrack) {
    const was = this.current;
    this.current = t;
    if (!was || was.path === t.path) return;
    const at = this.el.currentTime, playing = !this.el.paused;
    this.el.src = pathToFileURL(t.path).href;
    this.el.currentTime = at;
    if (playing) void this.el.play().catch(e => console.log("[player] rebind play failed:", e));
    this.onChange?.();
  }

  resume() {
    if (!this.current) return;
    // Paused longer than the threshold → restart at the crop start (iOS resume()).
    if (this.lastPausedAt !== null
        && Date.now() - this.lastPausedAt > LocalPlayer.AUTO_RESTART_MS) {
      this.el.currentTime = this.cropStartMs / 1000;
      this.endFired = false;
    }
    this.lastPausedAt = null;
    void this.el.play().catch(() => {});
  }
  pause() { this.el.pause(); this.lastPausedAt = Date.now(); }
  seekMs(ms: number) {
    this.el.currentTime = (ms + this.cropStartMs) / 1000;
    this.endFired = false;
    this.lastPausedAt = null;   // a deliberate seek is where the user wants to resume
    this.onChange?.();
  }
  stop() {
    this.onStop?.();
    this.el.pause(); this.el.removeAttribute("src"); this.current = undefined; this.onChange?.();
  }
}
