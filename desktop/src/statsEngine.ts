// Listening stats — the pure engine (spec §2.6, §3). Twin of
// musicApp/StatsEngine.swift; both are pinned by
// musicAppTests/Fixtures/plays-sample.json → stats-expected.json. All
// outputs are integers or strings so the twins can be compared exactly.
import { Segment, FxBucket, EndReason, addFx, segId } from "./playLog";
import { artistKey } from "./songMeta";
export { artistKey };

export interface Listen {
  lid: string;
  k: string;
  t: number;          // start, UTC ms
  wall: number;
  media: number;
  dur: number;
  end: EndReason;
  dev: "ios" | "desktop";   // device with the most wall
  tz: string;         // zone of the first segment
  fx: FxBucket[];
  ids: string[];      // segment ids (Remove a play)
}

export interface SongInfo { title: string; artists: string[]; version?: string | null }

const FALLBACK_GAP_MS = 120_000;
const CLOCK_SLACK_MS = 5_000;

/** Segments → listens: by lid, then the fallback merge for handoffs whose
 *  lid adoption failed (old clients). Duplicate segment ids are dropped. */
export function mergeListens(segs: Segment[]): Listen[] {
  const seen = new Set<string>();
  const groups = new Map<string, Segment[]>();
  for (const s of segs) {
    const id = segId(s);
    if (seen.has(id)) continue;
    seen.add(id);
    const g = groups.get(s.lid);
    if (g) g.push(s); else groups.set(s.lid, [s]);
  }
  const byT = (a: Segment, b: Segment) => a.t - b.t || a.seq - b.seq || (a.did < b.did ? -1 : a.did > b.did ? 1 : 0);
  let list = [...groups.values()].map(g => g.sort(byT));
  list.sort((a, b) => byT(a[0], b[0]) || (a[0].lid < b[0].lid ? -1 : 1));

  // Fallback merge, earliest first.
  const out: Segment[][] = [];
  for (const g of list) {
    const first = g[0];
    const host = out.find(e => {
      const last = e[e.length - 1];
      if (last.k !== first.k || !["handoff", "stop", "pause"].includes(last.end ?? "")) return false;
      if (e.some(x => x.did === first.did)) return false;
      const gap = first.t - (last.t + last.wall);
      return gap >= -CLOCK_SLACK_MS && gap <= FALLBACK_GAP_MS;
    });
    if (host) { host.push(...g); host.sort(byT); } else out.push(g);
  }

  return out.map(g => {
    const wallBy = new Map<"ios" | "desktop", number>();
    const fx: FxBucket[] = [];
    let wall = 0, media = 0, dur = 0;
    for (const s of g) {
      wall += s.wall; media += s.media; dur = Math.max(dur, s.dur);
      wallBy.set(s.dev, (wallBy.get(s.dev) ?? 0) + s.wall);
      for (const b of s.fx) addFx(fx, b, b.ms);
    }
    let dev = g[0].dev;
    for (const [d, w] of wallBy) if (w > (wallBy.get(dev) ?? 0)) dev = d;
    return { lid: g[0].lid, k: g[0].k, t: g[0].t, wall, media, dur, end: g[g.length - 1].end ?? "crash",
             dev, tz: g[0].tz, fx, ids: g.map(segId) };
  });
}

export const isPlay = (l: Pick<Listen, "wall" | "media" | "dur">) =>
  l.wall >= 30_000 || (l.dur > 0 && l.dur < 60_000 && l.media >= l.dur / 2);
export const isSkip = (l: Pick<Listen, "wall" | "end">) => l.end === "next" && l.wall < 30_000;

// ── Calendar in an IANA zone ──────────────────────────────────────────────

const fmts = new Map<string, Intl.DateTimeFormat>();
function fmt(zone: string) {
  let f = fmts.get(zone);
  if (!f) {
    f = new Intl.DateTimeFormat("en-US", { timeZone: zone, hourCycle: "h23", year: "numeric", month: "numeric",
      day: "numeric", hour: "numeric", minute: "numeric", second: "numeric", weekday: "short" });
    fmts.set(zone, f);
  }
  return f;
}
const WD = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];

export interface LocalParts { y: number; m: number; d: number; h: number; wd: number; min: number; s: number }
export function localParts(t: number, zone: string): LocalParts {
  const o: Record<string, string> = {};
  for (const p of fmt(zone).formatToParts(new Date(t))) o[p.type] = p.value;
  return { y: +o.year, m: +o.month, d: +o.day, h: +o.hour % 24, min: +o.minute, s: +o.second, wd: WD.indexOf(o.weekday) };
}

/** UTC ms of local midnight y-m-d in `zone` (m may overflow into the next year). */
export function zoneMidnight(y: number, m: number, d: number, zone: string): number {
  const target = Date.UTC(y, m - 1, d);
  let t = target;
  for (let i = 0; i < 3; i++) {
    const p = localParts(t, zone);
    const asUtc = Date.UTC(p.y, p.m - 1, p.d, p.h, p.min, p.s);
    t += target - asUtc;
  }
  return t;
}

export interface Period { start: number; end: number; zone: string; year: boolean; label: string }
export const monthPeriod = (y: number, m: number, zone: string): Period =>
  ({ start: zoneMidnight(y, m, 1, zone), end: zoneMidnight(y, m + 1, 1, zone), zone, year: false,
     label: `${y}-${String(m).padStart(2, "0")}` });
export const yearPeriod = (y: number, zone: string): Period =>
  ({ start: zoneMidnight(y, 1, 1, zone), end: zoneMidnight(y + 1, 1, 1, zone), zone, year: true, label: `${y}` });
export const previousPeriod = (p: Period): Period => {
  const lp = localParts(p.start, p.zone);
  return p.year ? yearPeriod(lp.y - 1, p.zone)
    : lp.m === 1 ? monthPeriod(lp.y - 1, 12, p.zone) : monthPeriod(lp.y, lp.m - 1, p.zone);
};

/** Day number (days since 1970-01-01 of the local date) — for streaks. */
const dayNo = (p: LocalParts) => Math.round(Date.UTC(p.y, p.m - 1, p.d) / 86_400_000);

// ── Stats ─────────────────────────────────────────────────────────────────

export interface RankedSong { k: string; plays: number; ms: number; rank: number }
export interface RankedArtist { key: string; name: string; plays: number; ms: number; rank: number }
export interface SoundSummary {
  speedX1000: number; pitchCents: number; bassX10: number; reverbPct: number;
  persona: "Slowed + Reverb" | "Slowed" | "Sped Up" | "Bass Heavy" | "Pitched" | "Mostly Untouched" | "Mixed";
  effectsPct: number;      // % of play time with any effect on
}
export interface Eligibility {
  rewind: boolean; topSong: boolean; topArtists: boolean; clock: boolean; sound: boolean; effects: boolean;
  months: number;          // year: months meeting the monthly minimum
  progress: { minutes: number; plays: number; days: number };
}
export interface PeriodStats {
  period: string;
  minutes: number; plays: number; skips: number;
  uniqueSongs: number; uniqueArtists: number; daysListened: number; longestStreak: number;
  minutesDelta: number | null;
  topSongs: RankedSong[]; topArtists: RankedArtist[];
  hours: number[]; weekdays: number[];
  firstListen: { k: string; t: number } | null;
  sound: SoundSummary | null;
  fx: { neverNormal: string[]; neverChanged: string[]; favourite: FxBucket | null };
  slowedDownloads: number;
  months: number[] | null;
  eligibility: Eligibility;
}

export const MONTHLY_MIN = { minutes: 60, plays: 20, days: 5 };
const TOP_N = 50;


export interface StatsInput {
  listens: Listen[];                       // any range; filtered to the period here
  period: Period;
  songs: Record<string, SongInfo>;
  merges?: Record<string, string>;         // artist key → artist key
  fxLog?: boolean;
}

export function computeStats(inp: StatsInput): PeriodStats {
  const { period } = inp;
  const inP = (l: Listen, p: Period) => l.t >= p.start && l.t < p.end;
  const all = inp.listens.filter(l => inP(l, period)).sort((a, b) => a.t - b.t || (a.lid < b.lid ? -1 : 1));
  const plays = all.filter(isPlay);
  const prevP = previousPeriod(period);
  const prevMs = inp.listens.filter(l => inP(l, prevP) && isPlay(l)).reduce((a, l) => a + l.wall, 0);
  const totalMs = plays.reduce((a, l) => a + l.wall, 0);
  const minutes = Math.floor(totalMs / 60_000);
  const prevMin = Math.floor(prevMs / 60_000);

  // Days, streak, hours, weekdays, months.
  const days = new Set<number>();
  const hours = Array(24).fill(0), weekdays = Array(7).fill(0);
  const monthMs = Array(12).fill(0);
  for (const l of plays) {
    const rp = localParts(l.t, period.zone);
    days.add(dayNo(rp));
    monthMs[rp.m - 1] += l.wall;
    const own = localParts(l.t, l.tz || period.zone);
    hours[own.h]++; weekdays[own.wd]++;
  }
  const sortedDays = [...days].sort((a, b) => a - b);
  let streak = 0, run = 0;
  for (let i = 0; i < sortedDays.length; i++) {
    run = i > 0 && sortedDays[i] === sortedDays[i - 1] + 1 ? run + 1 : 1;
    streak = Math.max(streak, run);
  }

  // Songs.
  const song = new Map<string, { plays: number; ms: number; first: number }>();
  for (const l of plays) {
    const s = song.get(l.k) ?? { plays: 0, ms: 0, first: l.t };
    s.plays++; s.ms += l.wall; s.first = Math.min(s.first, l.t);
    song.set(l.k, s);
  }
  const topSongs = [...song.entries()]
    .sort(([ka, a], [kb, b]) => b.plays - a.plays || b.ms - a.ms || a.first - b.first || (ka < kb ? -1 : ka > kb ? 1 : 0))
    .slice(0, TOP_N).map(([k, s], i) => ({ k, plays: s.plays, ms: s.ms, rank: i + 1 }));

  // Artists: every credited artist in full; spelling used by the most songs.
  const merge = (key: string) => {
    let k = key;
    for (let i = 0; i < 8 && inp.merges?.[k] && inp.merges[k] !== k; i++) k = inp.merges[k];
    return k;
  };
  const art = new Map<string, { plays: number; ms: number; names: Map<string, { songs: Set<string>; plays: number }> }>();
  for (const l of plays) {
    const info = inp.songs[l.k];
    if (!info) continue;
    const credited = new Set<string>();
    for (const name of info.artists) {
      const key = merge(artistKey(name));
      if (!key || credited.has(key)) continue;
      credited.add(key);
      const a = art.get(key) ?? { plays: 0, ms: 0, names: new Map() };
      a.plays++; a.ms += l.wall;
      const nm = a.names.get(name) ?? { songs: new Set<string>(), plays: 0 };
      nm.songs.add(l.k); nm.plays++; a.names.set(name, nm);
      art.set(key, a);
    }
  }
  // Shown name: the spelling used by the most songs, then by the most plays.
  const nameOf = (names: Map<string, { songs: Set<string>; plays: number }>) => [...names.entries()]
    .sort(([na, a], [nb, b]) => b.songs.size - a.songs.size || b.plays - a.plays
      || (na < nb ? -1 : na > nb ? 1 : 0))[0][0];
  const topArtists = [...art.entries()].map(([key, a]) => ({ key, name: nameOf(a.names), plays: a.plays, ms: a.ms }))
    .sort((a, b) => b.ms - a.ms || b.plays - a.plays || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0)
      || (a.key < b.key ? -1 : a.key > b.key ? 1 : 0))
    .slice(0, TOP_N).map((a, i) => ({ ...a, rank: i + 1 }));

  // Sound.
  const fxLog = inp.fxLog ?? true;
  let sound: SoundSummary | null = null;
  if (fxLog && minutes >= 60 && totalMs > 0) {
    let sp = 0, pi = 0, ba = 0, re = 0, fxMs = 0;
    let slowRev = 0, slow = 0, fast = 0, bass = 0, pitched = 0;
    for (const l of plays) {
      let inFx = 0;
      for (const b of l.fx) {
        const ms = Math.min(b.ms, l.wall - inFx);
        if (ms <= 0) continue;
        inFx += ms;
        sp += b.s * ms; pi += b.p * ms; ba += b.b * ms; re += b.r * ms;
        if (b.s < 950 && b.r > 15) slowRev += ms;
        if (b.s < 950) slow += ms;
        if (b.s > 1050) fast += ms;
        if (b.b > 30) bass += ms;
        if (b.p !== 0) pitched += ms;
      }
      sp += 1000 * (l.wall - inFx);
      fxMs += inFx;
    }
    const half = totalMs / 2;
    const persona: SoundSummary["persona"] =
      slowRev > half ? "Slowed + Reverb" : slow > half ? "Slowed" : fast > half ? "Sped Up"
      : bass > half ? "Bass Heavy" : pitched > half ? "Pitched" : fxMs < totalMs * 0.2 ? "Mostly Untouched" : "Mixed";
    sound = { speedX1000: Math.round(sp / totalMs), pitchCents: Math.round(pi / totalMs),
              bassX10: Math.round(ba / totalMs), reverbPct: Math.round(re / totalMs), persona,
              effectsPct: Math.round(fxMs * 100 / totalMs) };
  }

  // Effect claims.
  const neverNormal: string[] = [], neverChanged: string[] = [];
  const fav: FxBucket[] = [];
  if (fxLog) {
    for (const r of topSongs) {
      if (r.plays < 5) continue;
      const ls = plays.filter(l => l.k === r.k);
      if (ls.every(l => l.fx.filter(b => b.s !== 1000).reduce((a, b) => a + b.ms, 0) >= 0.95 * l.wall))
        neverNormal.push(r.k);
      if (ls.every(l => l.fx.length === 0)) neverChanged.push(r.k);
    }
    for (const l of plays) for (const b of l.fx) addFx(fav, b, b.ms);
  }
  let favourite: FxBucket | null = null;
  for (const b of fav) if (!favourite || b.ms > favourite.ms) favourite = b;

  const slowedDownloads = [...song.keys()].filter(k => /slowed/i.test(inp.songs[k]?.version ?? "")).length;

  // Eligibility.
  const meets = (min: number, n: number, d: number) =>
    min >= MONTHLY_MIN.minutes && n >= MONTHLY_MIN.plays && d >= MONTHLY_MIN.days;
  let monthsOk = 0;
  if (period.year) {
    for (let m = 1; m <= 12; m++) {
      const mp = monthPeriod(localParts(period.start, period.zone).y, m, period.zone);
      const mPlays = plays.filter(l => inP(l, mp));
      const mDays = new Set(mPlays.map(l => dayNo(localParts(l.t, period.zone)))).size;
      if (meets(Math.floor(mPlays.reduce((a, l) => a + l.wall, 0) / 60_000), mPlays.length, mDays)) monthsOk++;
    }
  }
  const eligibility: Eligibility = {
    rewind: period.year ? monthsOk >= 3 : meets(minutes, plays.length, days.size),
    topSong: (topSongs[0]?.plays ?? 0) >= 3,
    topArtists: topArtists.filter(a => a.plays >= 3).length >= 3,
    clock: plays.length >= 30,
    sound: sound !== null,
    effects: neverNormal.length + neverChanged.length > 0 || favourite !== null,
    months: monthsOk,
    progress: { minutes, plays: plays.length, days: days.size },
  };

  return {
    period: period.label,
    minutes, plays: plays.length, skips: all.filter(isSkip).length,
    uniqueSongs: song.size, uniqueArtists: art.size, daysListened: days.size, longestStreak: streak,
    minutesDelta: prevMin > 0 ? Math.round((minutes - prevMin) * 100 / prevMin) : null,
    topSongs, topArtists, hours, weekdays,
    firstListen: plays.length ? { k: plays[0].k, t: plays[0].t } : null,
    sound, fx: { neverNormal, neverChanged, favourite: favourite ? { ...favourite } : null },
    slowedDownloads,
    months: period.year ? monthMs.map(ms => Math.floor(ms / 60_000)) : null,
    eligibility,
  };
}

/** Firestore plays docs → segments, minus tombstoned ids (`x`). */
export function segmentsFromDocs(docs: { e?: Record<string, Segment>; x?: Record<string, boolean> }[]): Segment[] {
  const dead = new Set<string>();
  for (const d of docs) for (const id of Object.keys(d.x ?? {})) dead.add(id);
  const out: Segment[] = [];
  for (const d of docs) for (const [id, s] of Object.entries(d.e ?? {})) if (!dead.has(id)) out.push(s);
  return out;
}

/** UTC month docs to load for a period (M−1 .. M+1 around it). */
export function monthsToLoad(p: Period): string[] {
  const out: string[] = [];
  const s = new Date(p.start - 86_400_000 * 2), e = new Date(p.end + 86_400_000 * 2);
  let y = s.getUTCFullYear(), m = s.getUTCMonth();
  while (y < e.getUTCFullYear() || (y === e.getUTCFullYear() && m <= e.getUTCMonth())) {
    out.push(`${y}-${String(m + 1).padStart(2, "0")}`);
    m++; if (m === 12) { m = 0; y++; }
  }
  return out;
}
