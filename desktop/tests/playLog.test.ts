// PlayLogger core: replays the shared event scripts (twin: PlayLogTests.swift)
// and compares with playlog-expected.json; UPDATE_FIXTURES=1 rewrites it.
// Hand-checked assertions below pin the numbers the fixture must contain.
import * as fs from "fs";
import * as path from "path";
import { PlayLogger, JournalOp, FxSetting, PlayCtx, replayJournal, addFx, FxBucket, fxFrom,
  monthKey, playsDocId, segId } from "../src/playLog";

const FIX = path.join(__dirname, "..", "..", "..", "musicAppTests", "Fixtures");
const scripts = JSON.parse(fs.readFileSync(path.join(FIX, "playlog-scripts.json"), "utf8")).scripts as
  { name: string; steps: any[] }[];

export function runScript(steps: any[]): JournalOp[] {
  const ops: JournalOp[] = [];
  let now = 0, ids = 0, enabled = true, fxLog = true;
  const log = new PlayLogger({
    dev: "desktop", did: "dev12345",
    now: () => now, utc: () => ({ t: 1767225600000 + now, tq: 1 }),
    zone: () => ({ tz: "America/Chicago", z: -360 }),
    newId: () => `L${++ids}`, enabled: () => enabled, fxLog: () => fxLog,
    write: op => ops.push(JSON.parse(JSON.stringify(op))),
  });
  for (const s of steps) {
    now = s.at;
    switch (s.ev) {
      case "start": log.start({ k: s.k, dur: s.dur, ctx: s.ctx as PlayCtx },
                              { adoptLid: s.adopt ?? null, playing: s.playing ?? true }); break;
      case "play": log.setPlaying(true); break;
      case "pause": log.setPlaying(false); break;
      case "fx": log.setFx(s.f as FxSetting | null); break;
      case "will": log.willChange(s.reason); break;
      case "stop": log.stop(s.end ?? "stop"); break;
      case "loop": log.loopWrap(); break;
      case "tick": log.tick(); break;
      case "cp": log.checkpoint(); break;
      case "enabled": enabled = s.v; break;
      case "fxlog": fxLog = s.v; break;
      default: throw new Error("unknown ev " + s.ev);
    }
  }
  return ops;
}

let n = 0;
const check = (name: string, ok: boolean, info = "") => {
  n++; if (!ok) throw new Error(`playLog: ${name} ${info}`);
};

const got: Record<string, JournalOp[]> = {};
for (const s of scripts) got[s.name] = runScript(s.steps);
const expPath = path.join(FIX, "playlog-expected.json");
if (process.env.UPDATE_FIXTURES) fs.writeFileSync(expPath, JSON.stringify(got, null, 1) + "\n");
const exp = JSON.parse(fs.readFileSync(expPath, "utf8"));
for (const s of scripts) check(`fixture ${s.name}`, JSON.stringify(exp[s.name]) === JSON.stringify(got[s.name]),
  JSON.stringify(got[s.name]));

const closes = (name: string) => got[name].filter(o => o.op === "close").map(o => (o as any).seg);
{
  const c = closes("next after 45 s");
  check("next: two segments", c.length === 2);
  check("next: first", c[0].wall === 45000 && c[0].media === 45000 && c[0].end === "next" && c[0].k === "aaa"
    && c[0].lid === "L1" && c[0].seq === 0 && c[0].t === 1767225600000 && c[0].tz === "America/Chicago");
  check("next: second", c[1].wall === 5000 && c[1].end === "stop" && c[1].lid === "L2");
}
{
  const c = closes("under 1 s is not logged");
  check("short: only bbb", c.length === 1 && c[0].k === "bbb" && c[0].wall === 2100);
}
{
  const ops = got["short pause stays one listen, checkpoints every 10 s"];
  const cps = ops.filter(o => o.op === "cp").map(o => (o as any).seg.wall);
  check("cp walls", JSON.stringify(cps) === JSON.stringify([10000, 15000, 35000]), JSON.stringify(cps));
  const c = closes("short pause stays one listen, checkpoints every 10 s");
  check("one listen 55 s done", c.length === 1 && c[0].wall === 55000 && c[0].end === "done");
}
{
  const c = closes("30 min pause starts a new listen");
  check("long pause splits", c.length === 2 && c[0].end === "pause" && c[0].wall === 20000
    && c[1].wall === 30000 && c[1].lid !== c[0].lid && c[1].t === 1767225600000 + 1820000);
}
{
  const [c] = closes("effects: speed scales media, jitter merges, bypass is default");
  check("fx wall", c.wall === 40000);
  check("fx media", c.media === 10000 * 0.8 + 10000 * 0.805 + 20000, String(c.media));
  check("fx buckets", JSON.stringify(c.fx) === JSON.stringify([
    { s: 800, p: -300, b: 0, r: 0, ms: 20000 }, { s: 1000, p: 0, b: 60, r: 40, ms: 10000 }]), JSON.stringify(c.fx));
}
{
  const [c] = closes("more than 8 settings compacts");
  check("compact to 8", c.fx.length === 8 && c.fx.reduce((a: number, x: any) => a + x.ms, 0) === 45000, JSON.stringify(c.fx));
}
{
  const c = closes("repeat-one wrap");
  check("loop: two listens", c.length === 2 && c[0].end === "done" && c[0].wall === 60000 && c[1].wall === 30000
    && c[0].lid !== c[1].lid);
}
{
  const c = closes("handoff out and back keeps the lid, seq continues");
  check("handoff", c.length === 3 && c[0].lid === "REMOTE" && c[0].seq === 0 && c[0].end === "handoff"
    && c[1].lid === "REMOTE" && c[1].seq === 1 && c[1].end === "prev" && c[2].lid === "L1");
}
{
  const c = closes("history off logs nothing; fxLog off keeps media");
  check("history off", c.length === 1 && c[0].k === "bbb" && c[0].fx.length === 0 && c[0].media === 15000);
}
{
  const ops = got["starts paused, background checkpoint"];
  check("paused start + single cp", ops.length === 1 && ops[0].op === "cp" && (ops[0] as any).seg.wall === 3000);
}
{
  // Journal replay: crash, sent, torn line.
  // Ids restart at L1 per script, so use one script plus a renamed crash cp.
  const crash = JSON.parse(JSON.stringify(got["starts paused, background checkpoint"][0]));
  crash.seg.lid = "C1";
  const all = [...got["short pause stays one listen, checkpoints every 10 s"], ...got["next after 45 s"].map(o => {
    const c = JSON.parse(JSON.stringify(o)); c.seg.lid = "N" + c.seg.lid; return c; }), crash];
  const lines = all.map(o => JSON.stringify(o));
  const r0 = replayJournal(lines);
  const closedIds = all.filter(o => o.op === "close").map(o => segId((o as any).seg));
  check("replay: closes + crash", r0.pending.length === closedIds.length + 1
    && r0.pending.some(s => s.end === "crash" && s.wall === 3000));
  const r1 = replayJournal([...r0.lines, JSON.stringify({ op: "sent", id: closedIds[0] }), '{"op":"cl']);
  check("replay: sent dropped, torn ignored", r1.pending.length === r0.pending.length - 1);
  check("replay idempotent", JSON.stringify(replayJournal(r1.lines).lines) === JSON.stringify(r1.lines));
}
{
  const l: FxBucket[] = [];
  addFx(l, { s: 1000, p: 100, b: 0, r: 0 }, 5); addFx(l, { s: 1000, p: 105, b: 0, r: 0 }, 5);
  check("addFx jitter", l.length === 1 && l[0].ms === 10 && l[0].p === 100);
  check("fxFrom", fxFrom({ speed: 1, pitch: 0, bass: 0, reverb: 0, bypass: false }) === null
    && fxFrom({ speed: 0.8, pitch: -3, bass: 6, reverb: 40, bypass: true }) === null
    && JSON.stringify(fxFrom({ speed: 0.8, pitch: -3, bass: 6, reverb: 40, bypass: false })) === '{"s":800,"p":-300,"b":60,"r":40}');
  check("monthKey UTC", monthKey(Date.UTC(2026, 0, 31, 23, 59)) === "2026-01" && monthKey(Date.UTC(2026, 11, 1)) === "2026-12");
  check("docId", playsDocId("2026-03", 0) === "2026-03" && playsDocId("2026-03", 1) === "2026-03-2");
}
console.log(`playLog.test: ${n} checks passed`);
