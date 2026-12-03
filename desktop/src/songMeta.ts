// Song title / artist guesser. Pure (no I/O): download code hands it what
// yt-dlp reported plus what the library already knows, and gets back a
// clean title, the artists, featured artists, a version tag and a
// confidence score. Verbatim twin of musicApp/SongMeta.swift; both are
// pinned by the same fixture (musicAppTests/Fixtures/song-titles.json).
//
// Order of trust, highest first: user edit > YouTube Music metadata
// (yt-dlp `artists` + `track`) > title parse. LRCLIB never overrides on
// its own: it only says which of the two title orders it recognises.

export type SongConf = "high" | "med" | "low";
export type SongSource = "user" | "ytm" | "parse";

export interface SongMeta {
  title: string;
  artists: string[];
  feat: string[];
  version: string | null;
  src: SongSource;
  score: number; // 0..100; SHOW_THRESHOLD and up is shown in the library
  /** LRCLIB order counts when fetched; null = not checked or the check failed. */
  lrclib?: LrclibCheck | null;
}

/** What yt-dlp reported for one video. */
export interface RawSongInfo {
  ytTitle: string;
  ytArtists?: string[] | null;
  ytTrack?: string | null;
  channel?: string | null;
  /** Song name from another source (Spotify oEmbed) — when it equals one
   *  side of "A - B", the other side is the artist. */
  titleHint?: string | null;
}

/** LRCLIB result counts for the two orders of an "A - B" title: `ab` =
 *  results naming A as artist and B as title, `ba` the reverse. LRCLIB holds
 *  user-submitted entries with the fields swapped, so both are often > 0;
 *  the real order wins by a wide margin (measured: 20 vs 1–7). */
export interface LrclibCheck { ab: number; ba: number }

/** The order LRCLIB clearly prefers, or null when it can't tell. */
export function lrclibOrder(c: LrclibCheck | null | undefined): "ab" | "ba" | null {
  if (!c) return null;
  const hi = Math.max(c.ab, c.ba), lo = Math.min(c.ab, c.ba);
  if (hi < 3 || hi < 3 * lo) return null;
  return c.ab > c.ba ? "ab" : "ba";
}

export interface ResolveContext {
  /** artistKey → number of OTHER library songs credited to that artist. */
  knownArtists?: ReadonlyMap<string, number>;
  lrclib?: LrclibCheck | null;
}

/** Shown in place of the YouTube title at or above this score. */
export const SHOW_THRESHOLD = 70;

export function confOf(score: number): SongConf {
  return score >= 85 ? "high" : score >= SHOW_THRESHOLD ? "med" : "low";
}

/** Comparison key: diacritics folded, lowercase, letters and digits only. */
export function artistKey(s: string): string {
  return s.normalize("NFKD").replace(/[̀-ͯ]/g, "").toLowerCase()
    .replace(/[^\p{L}\p{N}]/gu, "");
}

// ── Normalisation ───────────────────────────────────────────────────────

const JUNK = ["official", "video", "audio", "lyric", "visualizer", "visualiser",
  "hd", "hq", "4k", "8k", "mv", "m/v", "explicit", "remaster", "out now",
  "premiere", "copyright free", "ncs", "eurodance", "soundtrack", "vietsub",
  "unnerfed", "from "];
const JUNK_PART = ["copyright free", "eurodance", "lyrics video", "vietsub",
  "soundtrack", "drumstep", "ncs"];
const VERSION_RE = /\b(?:super |ultra |mega |very )?(?:slowed|sped up|nightcore|reverb|hardstyle|extended|bass boosted|version)\b/i;
const FEAT_RE = /[([]?\s*\b(?:feat\.?|ft\.?|featuring)\s+([^()[\]\u0001]+?)\s*(?:[)\]]|$|(?=\s[([])|(?=\s*\u0001))/i;
const BRACKET_RE = /[([]([^()[\]]*)[)\]]/g;
const SEP_RE = /\s+[-–—|]\s+|\s*[-–—]\s+|(?<=\S)\s*\|\s*/;
const TAG = "\u0001"; // marks where a version/junk bracket was removed

function isJunk(inner: string): boolean {
  const low = inner.toLowerCase();
  return !inner.trim() || JUNK.some(j => {
    if (j.length <= 3) return new RegExp(`(^|[^a-z0-9])${j.replace("/", "\\/")}([^a-z0-9]|$)`).test(low);
    return low.includes(j);
  });
}

export function normalizeTitle(raw: string): string {
  let s = raw.normalize("NFKC");
  s = s.replace(/\s\[[A-Za-z0-9_-]{11}\]$/, "");                 // yt-dlp " [id]"
  s = s.replace(/[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}]/gu, "");
  s = s.replace(/\b(?:[a-z] ){3,}[a-z]\b/g, m => m.replace(/ /g, "")); // "s l o w e d"
  s = s.replace(/[“”]/g, '"').replace(/[‘’]/g, "'");
  return s;
}

function tidy(s: string): string {
  return s.split(TAG).join("").replace(/\s{2,}/g, " ").replace(/^[\s\-|:]+|[\s\-|]+$/g, "").trim();
}

export function splitArtists(a: string): string[] {
  return a.split(/,\s*|\s+&\s+|\s+x\s+|\s+vs\.?\s+|\s+_\s+/i)
    .map(x => x.trim()).filter(Boolean);
}

function splitFeat(s: string): string[] {
  return s.split(/,\s*|\s*&\s*|\s+and\s+/i).map(x => x.trim()).filter(Boolean);
}

/** Remove "feat. X" from one segment. With `cutAfter`, anything trailing an
 *  unbracketed feat clause goes too ("ft. Charlie Puth Furious 7 …"). */
function takeFeat(seg: string, cutAfter: boolean): { rest: string; feat: string[] } {
  const m = FEAT_RE.exec(seg);
  if (!m) return { rest: seg, feat: [] };
  const bracketed = /^[([]/.test(m[0].trim());
  const end = cutAfter && !bracketed ? seg.length : m.index + m[0].length;
  return { rest: seg.slice(0, m.index) + " " + seg.slice(end), feat: splitFeat(m[1]) };
}

export interface ParsedTitle {
  parts: string[];       // 1 = no separator; 2 = "A - B"
  hadTag: boolean[];     // per part: a version/junk bracket was removed from it
  feat: string[];
  versions: string[];
}

export function parseTitle(raw: string): ParsedTitle {
  let s = normalizeTitle(raw);
  s = s.replace(/"[^"]*"\s*$/, "");                               // trailing lyric quote
  const versions: string[] = [];
  s = s.replace(BRACKET_RE, (whole, inner: string) => {
    if (FEAT_RE.test(whole)) return whole;
    if (VERSION_RE.test(inner)) { versions.push(inner.replace(/\s+/g, " ").trim()); return TAG; }
    if (isJunk(inner)) return TAG;
    return whole;
  });
  const bare = /\s(slowed(?: \+ reverb)?)$/i.exec(s);
  if (bare) { versions.push(bare[1]); s = s.slice(0, bare.index) + TAG; }

  // Feat comes out per segment, after the split, so "Artist ft. X - Title"
  // keeps its title; trailing text after an unbracketed feat clause is junk
  // ("ft. Charlie Puth Furious 7 Soundtrack").
  const feat: string[] = [];
  let segs = s.split(SEP_RE).filter(p => tidy(p)).map(p => {
    const r = takeFeat(p, true);
    feat.push(...r.feat);
    return { text: r.rest, tag: p.includes(TAG) };
  });
  segs = segs.filter(g => tidy(g.text) && !JUNK_PART.some(j => g.text.toLowerCase().includes(j)));
  if (segs.length === 1) {                                        // "Fun.: We Are Young"
    const t = segs[0].text, c = t.indexOf(":");
    if (c > 0 && c < 12) segs = [{ text: t.slice(0, c), tag: false }, { text: t.slice(c + 1), tag: segs[0].tag }];
  }
  if (segs.length > 2) segs = [segs[0], { text: segs.slice(1).map(g => g.text).join(" - "),
    tag: segs.slice(1).some(g => g.tag) }];
  const parts = segs.map(g => tidy(g.text.split(TAG).join(" ")));
  return { parts: parts.length ? parts : [tidy(s)], hadTag: segs.map(g => g.tag), feat, versions };
}

/** A bare track name (yt-dlp `track`): strip tags and feat, never split. */
export function cleanTrack(track: string): { title: string; versions: string[]; feat: string[] } {
  const p = parseTitle(track.replace(/\s+[-–—]\s+/g, " ‐ "));
  const title = p.parts.join(" - ").replace(/ ‐ /g, " - ");
  return { title, versions: p.versions, feat: p.feat };
}

// ── Channel ─────────────────────────────────────────────────────────────

function channelKey(channel: string): string {
  return artistKey(normalizeTitle(channel).replace(/\s-\sTopic$/i, "")
    .replace(/vevo|official|music|\btv\b/gi, ""));
}

function channelMatches(channel: string | null | undefined, side: string): boolean {
  if (!channel) return false;
  const c = channelKey(channel);
  if (c.length < 3) return false;
  return splitArtists(side).some(a => {
    const k = artistKey(a);
    if (k.length < 2) return false;
    return c === k || (k.length >= 4 && c.startsWith(k)) || (c.length >= 4 && k.startsWith(c));
  });
}

function isAllCaps(s: string): boolean {
  const letters = s.replace(/[^\p{L}]/gu, "");
  return letters.length > 1 && letters === letters.toUpperCase();
}

function dedupe(names: string[]): string[] {
  const seen = new Set<string>(); const out: string[] = [];
  for (const n of names) {
    const k = artistKey(n);
    if (!k || seen.has(k)) continue;
    seen.add(k); out.push(n.trim());
  }
  return out;
}

// ── Resolver ────────────────────────────────────────────────────────────

export function resolveSong(info: RawSongInfo, ctx: ResolveContext = {}): SongMeta {
  const parsed = parseTitle(info.ytTitle);
  const version = parsed.versions.length ? parsed.versions.join(", ") : null;

  if (info.ytArtists?.length && info.ytTrack) {
    const t = cleanTrack(info.ytTrack);
    const artists = dedupe(info.ytArtists);
    const parsedArtists = parsed.parts.length === 2
      ? [...splitArtists(parsed.parts[0]), ...splitArtists(parsed.parts[1])].map(artistKey) : [];
    const agrees = artists.some(a => parsedArtists.includes(artistKey(a)));
    const versions = t.versions.length ? t.versions : parsed.versions;
    return {
      title: t.title, artists, feat: dedupe([...t.feat, ...parsed.feat]),
      version: versions.length ? versions.join(", ") : null,
      src: "ytm", score: agrees ? 95 : 85,
    };
  }

  if (parsed.parts.length < 2) {
    return { title: parsed.parts[0] ?? tidy(info.ytTitle), artists: [], feat: dedupe(parsed.feat),
      version, src: "parse", score: 30 };
  }

  const [A, B] = parsed.parts;
  const known = (side: string) => splitArtists(side)
    .some(a => (ctx.knownArtists?.get(artistKey(a)) ?? 0) >= 1);
  const order = lrclibOrder(ctx.lrclib);
  let flip = false, score: number;
  const hint = info.titleHint ? artistKey(info.titleHint) : "";
  if (order) { flip = order === "ba"; score = 90; }
  else if (hint && hint === artistKey(B)) score = 90;
  else if (hint && hint === artistKey(A)) { flip = true; score = 90; }
  else if (channelMatches(info.channel, A)) score = 90;
  else if (channelMatches(info.channel, B)) { flip = true; score = 85; }
  else if (known(A) && !known(B)) score = 85;
  else if (known(B) && !known(A)) { flip = true; score = 75; }
  else if (parsed.hadTag[0] && !parsed.hadTag[1]) { flip = true; score = 55; }
  else score = isAllCaps(A) && isAllCaps(B) ? 45 : 70;

  const artistSide = flip ? B : A, titleSide = flip ? A : B;
  return { title: titleSide, artists: dedupe(splitArtists(artistSide)),
    feat: dedupe(parsed.feat), version, src: "parse", score, lrclib: ctx.lrclib ?? null };
}

/** The two (artist, title) readings worth asking LRCLIB about. */
export function lrclibCandidates(ytTitle: string): { a: string; b: string } | null {
  const p = parseTitle(ytTitle);
  return p.parts.length === 2 ? { a: p.parts[0], b: p.parts[1] } : null;
}

/** True when an LRCLIB search result names this artist and title. */
export function lrclibMatches(result: { trackName?: string; artistName?: string },
                              artist: string, title: string): boolean {
  const ta = artistKey(result.artistName ?? ""), tt = artistKey(result.trackName ?? "");
  const wantT = artistKey(title);
  if (!ta || !tt || !wantT) return false;
  const artistHit = splitArtists(artist).some(a => {
    const k = artistKey(a);
    return k.length >= 2 && (ta === k || ta.includes(k));
  });
  return artistHit && (tt === wantT || tt.startsWith(wantT));
}

/** Count of songs per artist key, for ResolveContext.knownArtists. */
export function artistCounts(metas: Iterable<Pick<SongMeta, "artists">>): Map<string, number> {
  const m = new Map<string, number>();
  for (const s of metas) for (const a of s.artists) {
    const k = artistKey(a);
    if (k) m.set(k, (m.get(k) ?? 0) + 1);
  }
  return m;
}

// ── Cloud wire format (library doc field `song`) ────────────────────────
// Compact keys; twin of SongMeta.wire / SongMeta(wire:) in Swift.

export interface SongWire {
  t: string; a: string[]; f?: string[]; v?: string | null;
  src: SongSource; s: number; yt?: string | null; ch?: string | null;
}

export function songToWire(m: SongMeta & { ytTitle?: string | null; channel?: string | null }): SongWire {
  const w: SongWire = { t: m.title, a: m.artists, src: m.src, s: m.score };
  if (m.feat.length) w.f = m.feat;
  if (m.version) w.v = m.version;
  if (m.ytTitle) w.yt = m.ytTitle;
  if (m.channel) w.ch = m.channel;
  return w;
}

export function songFromWire(w: unknown): (SongMeta & { ytTitle: string; channel: string | null }) | null {
  const o = w as Partial<SongWire> | null;
  if (!o || typeof o.t !== "string" || !Array.isArray(o.a) || typeof o.s !== "number") return null;
  const src: SongSource = o.src === "user" || o.src === "ytm" ? o.src : "parse";
  const strs = (x: unknown) => Array.isArray(x) ? x.filter((y): y is string => typeof y === "string") : [];
  return { title: o.t, artists: strs(o.a), feat: strs(o.f), version: typeof o.v === "string" ? o.v : null,
    src, score: Math.max(0, Math.min(100, Math.round(o.s))),
    ytTitle: typeof o.yt === "string" ? o.yt : "", channel: typeof o.ch === "string" ? o.ch : null };
}

/** Which of a local and an incoming (cloud) value to keep. A user edit beats
 *  any guess; between two user edits the incoming one is newer (the doc is
 *  last-writer-wins); between two guesses the higher score wins, ties go to
 *  the incoming value, so every device converges on the same answer. */
export function pickSong<T extends Pick<SongMeta, "src" | "score">>(local: T | null | undefined,
                                                                    incoming: T | null | undefined): "local" | "incoming" {
  if (!incoming) return "local";
  if (!local) return "incoming";
  const lu = local.src === "user", iu = incoming.src === "user";
  if (lu !== iu) return lu ? "local" : "incoming";
  if (lu) return "incoming";
  return incoming.score >= local.score ? "incoming" : "local";
}

/** True when two values say the same thing (so no write is needed). */
export function sameSong(a: SongMeta | null | undefined, b: SongMeta | null | undefined): boolean {
  if (!a || !b) return !a && !b;
  const j = (m: SongMeta) => JSON.stringify([m.title, m.artists, m.feat, m.version ?? null, m.src, m.score]);
  return j(a) === j(b);
}
