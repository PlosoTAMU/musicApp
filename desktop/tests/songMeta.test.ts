// Title/artist guesser gate. Same fixture as the Swift twin
// (musicAppTests/SongMetaTests.swift): 166 real library titles, 145 with a
// hand-checked answer. Rules:
//  - Never confidently wrong: a shown guess (score >= SHOW_THRESHOLD) must
//    match the answer. Offline (no LRCLIB) a few order mistakes are allowed
//    and listed; with the recorded LRCLIB answers none are.
//  - Accuracy floors, so a regression in the parser shows up as a number.
import * as fs from "fs";
import * as path from "path";
import { resolveSong, artistKey, artistCounts, SHOW_THRESHOLD, SongMeta, LrclibCheck,
  parseTitle, lrclibMatches } from "../src/songMeta";

interface Want { artists: string[]; title: string; feat: string[]; version: string | null }
interface Case { raw: string; id: string; channel: string | null; ytArtists: string[] | null;
  ytTrack: string | null; want: Want | null; lrclib?: LrclibCheck | null }

const fx: Case[] = JSON.parse(fs.readFileSync(
  path.join(__dirname, "..", "..", "..", "musicAppTests", "Fixtures", "song-titles.json"), "utf8"));

const set = (xs: string[]) => JSON.stringify(xs.map(artistKey).sort());
function matches(g: SongMeta, w: Want): string | null {
  if (set(g.artists) !== set(w.artists)) return `artists ${JSON.stringify(g.artists)}`;
  if (artistKey(g.title) !== artistKey(w.title)) return `title ${JSON.stringify(g.title)}`;
  if (set(g.feat) !== set(w.feat)) return `feat ${JSON.stringify(g.feat)}`;
  if (artistKey(g.version ?? "") !== artistKey(w.version ?? "")) return `version ${JSON.stringify(g.version)}`;
  return null;
}

function run(useLrclib: boolean) {
  const info = (c: Case) => ({ ytTitle: c.raw, ytArtists: c.ytArtists, ytTrack: c.ytTrack, channel: c.channel });
  const pass1 = fx.map(c => resolveSong(info(c)));
  const all = artistCounts(pass1);
  let right = 0, shown = 0, known = 0;
  const confidentWrong: string[] = [];
  fx.forEach((c, i) => {
    const mine = artistCounts([pass1[i]]);
    const others = new Map([...all].map(([k, v]) => [k, v - (mine.get(k) ?? 0)]));
    const g = resolveSong(info(c), { knownArtists: others, lrclib: useLrclib ? c.lrclib ?? null : null });
    if (g.score >= SHOW_THRESHOLD) shown++;
    if (!c.want) return;
    known++;
    const why = matches(g, c.want);
    if (!why) right++;
    else if (g.score >= SHOW_THRESHOLD) confidentWrong.push(`${c.raw} → ${why} (score ${g.score})`);
  });
  return { right, known, shown, confidentWrong };
}

let n = 0;
function check(name: string, ok: boolean, detail = "") {
  n++;
  if (!ok) throw new Error(`${name} ${detail}`);
}

// Spot checks on parser pieces.
const p = parseTitle("MONTAGEM CORAL (SUPER SLOWED + REVERB)  - DJ HOLANDA");
check("tag side recorded", p.hadTag[0] === true && p.hadTag[1] === false, JSON.stringify(p));
check("lrclib match", lrclibMatches({ artistName: "Queen", trackName: "Don't Stop Me Now" }, "Queen", "Don't Stop Me Now"));
check("spotify hint flips", resolveSong({ ytTitle: "Sonne - Rammstein (Slowed)", titleHint: "Sonne" }).artists[0] === "Rammstein");
check("spotify hint confirms", resolveSong({ ytTitle: "Adele - Skyfall", titleHint: "Skyfall" }).score === 90);
check("lrclib miss", !lrclibMatches({ artistName: "Queen", trackName: "Bohemian Rhapsody" }, "Queen", "Don't Stop Me Now"));

const off = run(false);
console.log(`songMeta offline: ${off.right}/${off.known} right, ${off.shown}/${fx.length} shown, confidently wrong ${off.confidentWrong.length}`);
off.confidentWrong.forEach(x => console.log("   offline wrong: " + x));
check("offline accuracy >= 88%", off.right / off.known >= 0.88, `${off.right}/${off.known}`);
check("offline confidently wrong <= 3", off.confidentWrong.length <= 3, off.confidentWrong.join("; "));

if (fx.some(c => c.lrclib !== undefined)) {
  const on = run(true);
  console.log(`songMeta +LRCLIB: ${on.right}/${on.known} right, ${on.shown}/${fx.length} shown, confidently wrong ${on.confidentWrong.length}`);
  on.confidentWrong.forEach(x => console.log("   lrclib wrong: " + x));
  check("lrclib accuracy >= 90%", on.right / on.known >= 0.90, `${on.right}/${on.known}`);
  check("lrclib never confidently wrong", on.confidentWrong.length === 0, on.confidentWrong.join("; "));
}
console.log(`songMeta.test: ${n} checks passed`);

// ── download.ts info parsing + SongStore (fake storage and LRCLIB) ──────
import { parseInfoLines, INFO_TEMPLATE } from "../src/download";
import { SongStore } from "../src/songStore";
{
  const line = '{"id": "h-gu0jzTHLw", "title": "MONTAGEM BAIL\\u00c3O (Super Slowed)", "track": "MONTAGEM BAIL\\u00c3O (Super Slowed)", "artists": ["Repsaj", "MXZI", "ATLXS", "Mc Jhey", "MC Jhey"], "channel": "repsaj"}';
  const info = parseInfoLines("garbage\n" + line + "\n");
  check("info parsed", info?.id === "h-gu0jzTHLw" && info?.artists?.length === 5, JSON.stringify(info));
  check("info template is after_move", INFO_TEMPLATE.startsWith("after_move:"));
  check("no info", parseInfoLines("") === null);
  const plain = parseInfoLines('{"id": "-q6gUoJgZCM", "title": "Adele - Skyfall (Lyrics)", "channel": "7clouds"}');
  check("plain info", plain?.track === null && plain?.artists === null && plain?.channel === "7clouds");

  const mem: Record<string, string> = {};
  const storage = { getItem: (k: string) => mem[k] ?? null, setItem: (k: string, v: string) => { mem[k] = v; } };
  const calls: string[] = [];
  const fakeFetch = async (u: string) => {
    calls.push(u);
    const q = new URL(u).searchParams;
    const artist = q.get("artist_name"), track = q.get("track_name");
    // Queen recorded right 20×, swapped once — like the real LRCLIB.
    const rows = artist === "Queen" && track === "Don't Stop Me Now"
      ? Array(20).fill({ artistName: "Queen", trackName: "Don't Stop Me Now" })
      : artist === "Don't Stop Me Now" ? [{ artistName: "Don't Stop Me Now", trackName: "Queen" }] : [];
    return { ok: true, json: async () => rows };
  };
  (globalThis as any).__asyncTests.push((async () => {
    const st = new SongStore(storage, fakeFetch);
    const q = await st.learn({ id: "aaaaaaaaaaa", title: "Don't Stop Me Now - Queen (Lyrics)", channel: "FM Tender" });
    check("lrclib flips order", q.artists[0] === "Queen" && q.title === "Don't Stop Me Now" && q.score === 90, JSON.stringify(q));
    check("two lrclib calls", calls.length === 2, String(calls.length));
    check("display shows guess", st.display("aaaaaaaaaaa", "x").artist === "Queen");
    const y = await st.learn({ id: "h-gu0jzTHLw", title: "MONTAGEM BAILÃO (Super Slowed)", track: "MONTAGEM BAILÃO (Super Slowed)",
      artists: ["Repsaj", "MXZI", "ATLXS", "Mc Jhey", "MC Jhey"], channel: "repsaj" });
    check("ytm skips lrclib", calls.length === 2 && y.src === "ytm" && y.artists.length === 4, JSON.stringify(y));
    const low = await st.learn({ id: "bbbbbbbbbbb", title: "TIKI TIKI (Slowed)", channel: "HyperTunes" });
    check("low guess not shown", st.display("bbbbbbbbbbb", "TIKI TIKI (Slowed)").title === "TIKI TIKI (Slowed)" && low.score < 70);
    st.setUser("bbbbbbbbbbb", { title: "TIKI TIKI", artists: ["Some Artist"] });
    await st.learn({ id: "bbbbbbbbbbb", title: "TIKI TIKI (Slowed)", channel: "HyperTunes" });
    check("user edit survives re-download", st.get("bbbbbbbbbbb")?.artists[0] === "Some Artist");
    check("persisted", JSON.parse(mem["pulsor.songMeta.v1"])["aaaaaaaaaaa"].artists[0] === "Queen");
    check("search folds accents", st.searchText("h-gu0jzTHLw").includes("bailao") && st.searchText("h-gu0jzTHLw").includes("bailão"));
    const offline = new SongStore(storage, async () => { throw new Error("offline"); });
    check("offline lrclib → null", (await offline.lrclibCheck("A - B")) === null);
    // Backfill: songs already in the folder get guessed from the file name.
    const bf = new SongStore(storage, fakeFetch);
    let batches = 0;
    const done = await bf.backfill([{ yt: "ccccccccccc", name: "Adele - Skyfall (Lyrics)" },
      { yt: "aaaaaaaaaaa", name: "ignored, already known" }, { name: "no yt id" }], () => batches++, 0);
    check("backfill guessed new only", done === 1 && bf.get("ccccccccccc")?.artists[0] === "Adele", String(done));
    check("backfill rendered", batches === 1);
    check("backfill once per run", (await bf.backfill([{ yt: "ccccccccccc", name: "x" }], () => {}, 0)) === 0);
    const off2 = new SongStore({ getItem: () => null, setItem: () => {} }, async () => { throw new Error("offline"); });
    await off2.backfill([{ yt: "ddddddddddd", name: "Adele - Skyfall" }], () => {}, 0);
    check("offline guess kept, marked for retry", off2.get("ddddddddddd")?.artists[0] === "Adele" && off2.needs("ddddddddddd", "Adele - Skyfall"));
    check("no retry loop in same run", (await off2.backfill([{ yt: "ddddddddddd", name: "Adele - Skyfall" }], () => {}, 0)) === 0);
    // Cloud sync: local changes notify, remote values merge by pickSong.
    const pushed: string[] = [];
    const sy = new SongStore({ getItem: () => null, setItem: () => {} }, fakeFetch);
    sy.onLocalChange = yt => pushed.push(yt);
    await sy.learn({ id: "eeeeeeeeeee", title: "Adele - Skyfall (Lyrics)", channel: "7clouds" });
    check("learn notifies", pushed.join() === "eeeeeeeeeee");
    check("wire present", sy.wireFor("eeeeeeeeeee")?.t === "Skyfall");
    check("lower remote ignored", !sy.applyRemote("eeeeeeeeeee", { t: "Adele", a: ["Skyfall"], src: "parse", s: 45 }));
    check("remote user edit wins", sy.applyRemote("eeeeeeeeeee", { t: "Skyfall (007)", a: ["Adele"], src: "user", s: 100 })
      && sy.display("eeeeeeeeeee", "x").title === "Skyfall (007)");
    check("remote apply does not echo", pushed.length === 1);
    await sy.learn({ id: "eeeeeeeeeee", title: "Adele - Skyfall (Lyrics)", channel: "7clouds" });
    check("guess never replaces synced user edit", sy.get("eeeeeeeeeee")?.title === "Skyfall (007)" && pushed.length === 1);
    check("unknown remote stored", sy.applyRemote("fffffffffff", { t: "Halo", a: ["Beyoncé"], src: "parse", s: 90 })
      && sy.get("fffffffffff")?.artists[0] === "Beyoncé");
    await sy.learn({ id: "fffffffffff", title: "Beyonce - Halo", channel: null });
    check("weaker local guess keeps synced value", sy.get("fffffffffff")?.title === "Halo" && pushed.length === 1);
    check("synced value still records LRCLIB", !!sy.get("fffffffffff")?.lrclib && !sy.needs("fffffffffff", "Beyonce - Halo"));
    sy.setUser("fffffffffff", { title: "Halo", artists: ["Beyoncé"] });
    check("user edit notifies", pushed.length === 2);
    console.log(`songStore: ok (${n} checks)`);
  })());
}

// ── Wire format + merge rule (twin: SongMetaTests.testWire) ─────────────
import { songToWire, songFromWire, pickSong, sameSong } from "../src/songMeta";
{
  const m = resolveSong({ ytTitle: "Clean Bandit - Rockabye (feat. Sean Paul & Anne-Marie) [Official Video]", channel: "Clean Bandit" });
  const w = songToWire({ ...m, ytTitle: "Clean Bandit - Rockabye (feat. Sean Paul & Anne-Marie) [Official Video]", channel: "Clean Bandit" });
  check("wire compact", JSON.stringify(w) === JSON.stringify({ t: "Rockabye", a: ["Clean Bandit"], src: "parse", s: 90,
    f: ["Sean Paul", "Anne-Marie"], yt: "Clean Bandit - Rockabye (feat. Sean Paul & Anne-Marie) [Official Video]", ch: "Clean Bandit" }), JSON.stringify(w));
  const back = songFromWire(w)!;
  check("wire round trip", sameSong(back, m) && back.channel === "Clean Bandit");
  check("wire rejects junk", songFromWire({ t: 1 }) === null && songFromWire(null) === null);
  check("wire clamps score", songFromWire({ t: "x", a: [], s: 400, src: "weird" })!.score === 100
    && songFromWire({ t: "x", a: [], s: 400, src: "weird" })!.src === "parse");
  const g = (src: "user" | "parse", score: number) => ({ src, score });
  check("user beats guess", pickSong(g("user", 100), g("parse", 95)) === "local" && pickSong(g("parse", 95), g("user", 100)) === "incoming");
  check("newer user edit wins", pickSong(g("user", 100), g("user", 100)) === "incoming");
  check("higher guess wins", pickSong(g("parse", 90), g("parse", 70)) === "local" && pickSong(g("parse", 70), g("parse", 90)) === "incoming");
  check("tie goes incoming", pickSong(g("parse", 70), g("parse", 70)) === "incoming");
  check("missing sides", pickSong(null, g("parse", 1)) === "incoming" && pickSong(g("parse", 1), null) === "local");
}
