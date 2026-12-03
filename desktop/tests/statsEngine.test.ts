// StatsEngine: plays-sample.json → stats-expected.json (twin:
// StatsEngineTests.swift). UPDATE_FIXTURES=1 rewrites the expected file. The
// sample's "check" block was computed independently in Python
// (ci/gen_plays_sample.py); the engine must agree with it.
import * as fs from "fs";
import * as path from "path";
import { mergeListens, computeStats, segmentsFromDocs, monthPeriod, yearPeriod, isPlay, isSkip,
  zoneMidnight, localParts, monthsToLoad, previousPeriod, Listen } from "../src/statsEngine";
import { Segment } from "../src/playLog";

const FIX = path.join(__dirname, "..", "..", "..", "musicAppTests", "Fixtures");
const sample = JSON.parse(fs.readFileSync(path.join(FIX, "plays-sample.json"), "utf8"));
let n = 0;
const check = (name: string, ok: boolean, info: unknown = "") => {
  n++; if (!ok) throw new Error(`statsEngine: ${name} ${typeof info === "string" ? info : JSON.stringify(info)}`);
};

export function runSample(s: any) {
  const listens = mergeListens(segmentsFromDocs(s.docs));
  const periods: Record<string, unknown> = {};
  for (const p of s.periods) {
    const per = p.m ? monthPeriod(p.y, p.m, s.zone) : yearPeriod(p.y, s.zone);
    periods[per.label] = computeStats({ listens, period: per, songs: s.songs, merges: s.merges });
  }
  return { listens: listens.length, periods };
}

const got = runSample(sample);
const expPath = path.join(FIX, "stats-expected.json");
if (process.env.UPDATE_FIXTURES) fs.writeFileSync(expPath, JSON.stringify(got, null, 1) + "\n");
const exp = JSON.parse(fs.readFileSync(expPath, "utf8"));
check("matches stats-expected.json", JSON.stringify(exp) === JSON.stringify(got));
check("listens = Python's (tombstone dropped, handoffs merged)", got.listens === 620, got.listens);

for (const [label, c] of Object.entries(sample.check as Record<string, any>)) {
  const st = (got.periods as any)[label];
  for (const f of ["minutes", "plays", "skips", "uniqueSongs"]) check(`${label} ${f}`, st[f] === c[f], [st[f], c[f]]);
  check(`${label} days`, st.daysListened === c.days, [st.daysListened, c.days]);
  check(`${label} top song`, st.topSongs[0].k === c.topSong, [st.topSongs[0].k, c.topSong]);
}
{
  const nov = (got.periods as any)["2026-11"], dec = (got.periods as any)["2026-12"], yr = (got.periods as any)["2026"];
  check("delta vs Oct", nov.minutesDelta !== null && dec.minutesDelta === Math.round((dec.minutes - nov.minutes) * 100 / nov.minutes));
  check("Nov eligible", nov.eligibility.rewind && nov.eligibility.topSong && nov.eligibility.clock);
  check("year: months", yr.months.length === 12 && yr.months[10] === nov.minutes && yr.months[11] === dec.minutes
    && yr.eligibility.months >= 2, yr.months);
  check("hours sum = plays", nov.hours.reduce((a: number, b: number) => a + b, 0) === nov.plays);
  check("sound persona present", nov.sound && typeof nov.sound.persona === "string", nov.sound);
  check("ranks 1..", nov.topSongs.every((s: any, i: number) => s.rank === i + 1));
  check("favourite setting", nov.fx.favourite && nov.fx.favourite.s === 800, nov.fx.favourite);
}

// ── Small hand cases ──────────────────────────────────────────────────────
const S = (o: Partial<Segment>): Segment => ({ v: 1, lid: "L", dev: "ios", did: "d1", seq: 0, k: "a", t: 0, tq: 1,
  tz: "UTC", z: 0, wall: 0, media: 0, dur: 200000, end: "done", ctx: "single", fx: [], ...o });
{
  // Fallback merge: different lids, handoff, 4 s gap, other device → one listen.
  const ls = mergeListens([
    S({ lid: "A", t: 0, wall: 20000, media: 20000, end: "handoff" }),
    S({ lid: "B", did: "d2", dev: "desktop", t: 24000, wall: 15000, media: 15000, end: "next" }),
  ]);
  check("fallback merge", ls.length === 1 && ls[0].wall === 35000 && ls[0].end === "next" && ls[0].dev === "ios");
  check("merged listen is a play", isPlay(ls[0]) && !isSkip(ls[0]));
  // Same device, or gap over 120 s, or ended "done": no merge.
  check("no merge same device", mergeListens([S({ lid: "A", end: "handoff", wall: 1000 }),
    S({ lid: "B", t: 2000, wall: 1000 })]).length === 2);
  check("no merge big gap", mergeListens([S({ lid: "A", end: "stop", wall: 1000 }),
    S({ lid: "B", did: "d2", t: 200000, wall: 1000 })]).length === 2);
  check("no merge after done", mergeListens([S({ lid: "A", end: "done", wall: 1000 }),
    S({ lid: "B", did: "d2", t: 2000, wall: 1000 })]).length === 2);
  check("duplicate ids once", mergeListens([S({ wall: 5000 }), S({ wall: 5000 })])[0].wall === 5000);
  check("play rules", isPlay({ wall: 30000, media: 0, dur: 0 }) && !isPlay({ wall: 29999, media: 29999, dur: 200000 })
    && isPlay({ wall: 20000, media: 20000, dur: 40000 }) && !isPlay({ wall: 19000, media: 19000, dur: 40000 }));
  check("skip rule", isSkip({ wall: 29999, end: "next" }) && !isSkip({ wall: 29999, end: "done" }));
}
{
  // DST: Chicago, Nov 2026 starts at 05:00Z (CDT), Dec at 06:00Z (CST).
  check("zone midnight CDT", zoneMidnight(2026, 11, 1, "America/Chicago") === Date.UTC(2026, 10, 1, 5));
  check("zone midnight CST", zoneMidnight(2026, 12, 1, "America/Chicago") === Date.UTC(2026, 11, 1, 6));
  check("month overflow", zoneMidnight(2026, 13, 1, "UTC") === Date.UTC(2027, 0, 1));
  const p = localParts(Date.UTC(2026, 10, 1, 4, 30), "America/Chicago");
  check("local parts", p.y === 2026 && p.m === 10 && p.d === 31 && p.h === 23 && p.wd === 6, p);
  check("prev of Jan is Dec", previousPeriod(monthPeriod(2027, 1, "UTC")).label === "2026-12");
  check("months to load", JSON.stringify(monthsToLoad(monthPeriod(2026, 11, "America/Chicago")))
    === '["2026-10","2026-11","2026-12"]');
}
{
  // Streak, persona, claims on a tiny month (UTC).
  const day = (d: number, h = 12) => Date.UTC(2026, 2, d, h);
  const mk = (i: number, t: number, k: string, fx: any[] = []): Listen => ({ lid: "L" + i, k, t, wall: 3_600_000,
    media: 3_600_000, dur: 200000, end: "done", dev: "ios", tz: "UTC", fx, ids: [] });
  const slow = [{ s: 800, p: 0, b: 0, r: 40, ms: 3_600_000 }];
  const ls = [1, 2, 3, 5, 6].map((d, i) => mk(i, day(d), "x", slow))
    .concat([7, 8].map((d, i) => mk(10 + i, day(d), "y")));
  const st = computeStats({ listens: ls, period: monthPeriod(2026, 3, "UTC"),
    songs: { x: { title: "X", artists: ["Ä B", "C"] }, y: { title: "Y", artists: ["a b"], version: "Slowed" } } });
  check("streak 4", st.longestStreak === 4 && st.daysListened === 7, st);
  check("persona", st.sound?.persona === "Slowed + Reverb" && st.sound.speedX1000 === Math.round((5 * 800 + 2 * 1000) / 7), st.sound);
  check("artists merged by key, both credited", st.topArtists[0].key === "ab" && st.topArtists[0].plays === 7
    && st.topArtists[0].name === "Ä B" && st.topArtists[1].key === "c", st.topArtists);
  check("never normal speed (5 plays)", JSON.stringify(st.fx.neverNormal) === '["x"]');
  check("slowed downloads", st.slowedDownloads === 1);
  const merged = computeStats({ listens: ls, period: monthPeriod(2026, 3, "UTC"),
    songs: { x: { title: "X", artists: ["C"] }, y: { title: "Y", artists: ["Cee"] } }, merges: { cee: "c" } });
  check("artist merges", merged.topArtists.length === 1 && merged.topArtists[0].plays === 7);
  check("empty month", computeStats({ listens: [], period: monthPeriod(2026, 4, "UTC"), songs: {} }).firstListen === null);
}
console.log(`statsEngine.test: ${n} checks passed`);
