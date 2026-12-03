// Desktop store for guessed song metadata, keyed by YouTube id. Filled at
// download time from yt-dlp's info (download.ts) + an LRCLIB order check,
// read by the library rows. localStorage, like the replicator's shadow map:
// it is per-machine state, the music folder stays plain audio files.
import { resolveSong, artistCounts, artistKey, lrclibCandidates, lrclibMatches,
  SongMeta, LrclibCheck, SHOW_THRESHOLD, SongWire, songToWire, songFromWire, pickSong, sameSong } from "./songMeta";
import type { YtInfo } from "./download";

export interface StoredSong extends SongMeta {
  ytTitle: string;
  channel: string | null;
}

const KEY = "pulsor.songMeta.v1";
const LRCLIB_UA = "Pulsor (https://github.com/PlosoTAMU/musicApp)";

type Fetch = (url: string, init?: { headers?: Record<string, string> }) =>
  Promise<{ ok: boolean; json(): Promise<unknown> }>;

export class SongStore {
  private map: Record<string, StoredSong> = {};
  /** A local guess or edit changed `yt` — ui.ts pushes it to the library doc. */
  onLocalChange?: (yt: string) => void;

  constructor(private storage: Pick<Storage, "getItem" | "setItem"> = localStorage,
              private fetcher: Fetch = (u, i) => fetch(u, i)) {
    try { this.map = JSON.parse(storage.getItem(KEY) ?? "{}") ?? {}; } catch { this.map = {}; }
  }

  get(yt: string | undefined): StoredSong | undefined { return yt ? this.map[yt] : undefined; }

  /** Title and artist line for a row: the guess when it is confident
   *  enough, otherwise the file's own name and no artist line. */
  display(yt: string | undefined, fallbackName: string): { title: string; artist: string; version: string } {
    const s = this.get(yt);
    if (!s || s.score < SHOW_THRESHOLD) return { title: fallbackName, artist: "", version: "" };
    return { title: s.title, artist: s.artists.join(", "), version: s.version ?? "" };
  }

  /** Two LRCLIB searches, one per order. Null when offline or LRCLIB fails:
   *  the guess then stands on the title parse alone. */
  async lrclibCheck(ytTitle: string): Promise<LrclibCheck | null> {
    const c = lrclibCandidates(ytTitle);
    if (!c) return null;
    const count = async (artist: string, title: string) => {
      const u = `https://lrclib.net/api/search?track_name=${encodeURIComponent(title)}` +
        `&artist_name=${encodeURIComponent(artist)}`;
      const r = await this.fetcher(u, { headers: { "User-Agent": LRCLIB_UA } });
      if (!r.ok) throw new Error(`lrclib ${u}`);
      const rows = await r.json() as { trackName?: string; artistName?: string }[];
      return Array.isArray(rows) ? rows.filter(x => lrclibMatches(x, artist, title)).length : 0;
    };
    try {
      const [ab, ba] = await Promise.all([count(c.a, c.b), count(c.b, c.a)]);
      return { ab, ba };
    } catch { return null; }
  }

  /** Guess and remember metadata for a freshly downloaded video. A user
   *  edit (src "user") is never overwritten by a later guess. */
  async learn(info: YtInfo): Promise<StoredSong> {
    const prev = this.map[info.id];
    if (prev?.src === "user") return prev;
    const known = this.knownArtists(info.id);
    const hasYtm = !!(info.artists?.length && info.track);
    const lrclib = hasYtm ? null : await this.lrclibCheck(info.title);
    const meta = resolveSong({ ytTitle: info.title, ytArtists: info.artists, ytTrack: info.track,
      channel: info.channel, titleHint: info.titleHint }, { knownArtists: known, lrclib });
    const stored: StoredSong = { ...meta, ytTitle: info.title, channel: info.channel ?? null };
    // Re-read after the LRCLIB wait: an edit (here or synced) may have landed.
    const cur = this.map[info.id];
    if (cur?.src === "user") return cur;
    return this.commitGuess(info.id, cur, stored, lrclib);
  }

  private commitGuess(id: string, prev: StoredSong | undefined, stored: StoredSong,
                      lrclib: LrclibCheck | null): StoredSong {
    // A value another device already synced may be better (higher score).
    // Keep it, but record the LRCLIB result so `needs` stops asking.
    if (prev && pickSong(prev, stored) === "local") {
      if (!prev.lrclib && lrclib) { prev.lrclib = lrclib; this.save(); }
      return prev;
    }
    this.map[id] = stored;
    this.save();
    if (!sameSong(prev, stored)) this.onLocalChange?.(id);
    return stored;
  }

  /** True when a song has no guess yet, or a title-parse guess whose LRCLIB
   *  check never completed (offline at the time). Twin of
   *  DownloadManager.needsSongMeta. */
  needs(yt: string, name: string): boolean {
    const m = this.map[yt];
    if (!m) return true;
    return m.src === "parse" && !m.lrclib && lrclibCandidates(m.ytTitle || name) !== null;
  }

  private backfilling = false;
  private tried = new Set<string>();  // once per app run, so offline can't loop

  /** One-time guess for songs already in the folder before the guesser
   *  existed (and a retry for failed LRCLIB checks). Works from the file
   *  name; one LRCLIB pair at a time; `onBatch` after every 20 songs. */
  async backfill(tracks: { yt?: string; name: string }[], onBatch: () => void,
                 pauseMs = 120): Promise<number> {
    if (this.backfilling) return 0;
    const todo = tracks.filter((t): t is { yt: string; name: string } =>
      !!t.yt && !this.tried.has(t.yt) && this.needs(t.yt, t.name));
    if (!todo.length) return 0;
    this.backfilling = true;
    try {
      let n = 0;
      for (const t of todo) {
        this.tried.add(t.yt);
        const prev = this.map[t.yt];
        await this.learn({ id: t.yt, title: prev?.ytTitle || t.name, channel: prev?.channel ?? null });
        if (++n % 20 === 0) onBatch();
        if (pauseMs) await new Promise(r => setTimeout(r, pauseMs));
      }
      onBatch();
      return n;
    } finally { this.backfilling = false; }
  }

  /** Artist counts over every OTHER stored song (the library's own vote). */
  knownArtists(exceptYt?: string): Map<string, number> {
    return artistCounts(Object.entries(this.map)
      .filter(([yt, s]) => yt !== exceptYt && s.score >= SHOW_THRESHOLD).map(([, s]) => s));
  }

  /** User correction from Song Info: always wins, score 100. */
  setUser(yt: string, edit: { title: string; artists: string[]; feat?: string[]; version?: string | null }) {
    const prev = this.map[yt];
    this.map[yt] = { title: edit.title.trim(), artists: edit.artists.map(a => a.trim()).filter(Boolean),
      // null clears the version; only an absent field keeps the old one.
      feat: edit.feat ?? prev?.feat ?? [], version: edit.version !== undefined ? edit.version : (prev?.version ?? null),
      src: "user", score: 100, ytTitle: prev?.ytTitle ?? edit.title, channel: prev?.channel ?? null };
    this.save();
    this.onLocalChange?.(yt);
  }

  /** The doc field for a yt, or undefined when nothing is known. */
  wireFor(yt: string): SongWire | undefined {
    const s = this.map[yt];
    return s ? songToWire(s) : undefined;
  }

  /** The cloud holds a guess over this device's correction (written by a
   *  device that hadn't seen it yet): the caller pushes the correction back. */
  shouldHeal(yt: string, wire: unknown): boolean {
    const incoming = songFromWire(wire), cur = this.map[yt];
    return !!incoming && cur?.src === "user" && incoming.src !== "user" && !sameSong(cur, incoming);
  }

  /** Another device's value arrived. Keeps whichever pickSong prefers;
   *  returns true when the stored value changed (caller rerenders). */
  applyRemote(yt: string, wire: unknown): boolean {
    const incoming = songFromWire(wire);
    if (!incoming) return false;
    const prev = this.map[yt];
    if (pickSong(prev, incoming) === "local" || sameSong(prev, incoming)) return false;
    this.map[yt] = { ...incoming, ytTitle: incoming.ytTitle || prev?.ytTitle || "",
      channel: incoming.channel ?? prev?.channel ?? null, lrclib: prev?.lrclib ?? null };
    this.save();
    return true;
  }

  /** Every artist key known to the store, for search. */
  searchText(yt: string | undefined): string {
    const s = this.get(yt);
    if (!s) return "";
    const all = [s.title, ...s.artists, ...s.feat].join(" ");
    // Both the plain key (what the search box uses) and the accent-folded one.
    return all.toLowerCase().replace(/[^\p{L}\p{N}]/gu, "") + " " + artistKey(all);
  }

  private save() { this.storage.setItem(KEY, JSON.stringify(this.map)); }
}

/** Song Info wording — twin of SongInfoSheet.provenance / confidenceText. */
export function provenanceText(m: Pick<SongMeta, "src" | "lrclib">): string {
  if (m.src === "user") return "You";
  if (m.src === "ytm") return "YouTube Music";
  const c = m.lrclib;
  const hi = c ? Math.max(c.ab, c.ba) : 0, lo = c ? Math.min(c.ab, c.ba) : 0;
  return c && hi >= 3 && hi >= 3 * lo ? "Video title, checked with LRCLIB" : "Video title";
}

export function confidenceText(score: number): string {
  if (score >= 85) return "High";
  if (score >= SHOW_THRESHOLD) return "Medium";
  return "Low. The library shows the video title until you check it.";
}
