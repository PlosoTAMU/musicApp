#!/usr/bin/env python3
"""Writes musicAppTests/Fixtures/plays-sample.json: a seeded, realistic play
history (Oct to Dec 2026, America/Chicago, across the Nov 1 DST change) as
Firestore plays docs, for the StatsEngine twins and the DEBUG Stats screens.

It also computes the headline numbers for November and for 2026 on its own
(simple Python, no shared code with the engines) and stores them under
"check": the TS test asserts the engine agrees, which is the hand check.

Usage: python3 ci/gen_plays_sample.py
"""
import json, random, uuid
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FIX = ROOT / "musicAppTests" / "Fixtures"
ZONE = "America/Chicago"
TZ = ZoneInfo(ZONE)
rng = random.Random(20261202)

titles = json.loads((FIX / "song-titles.json").read_text())
songs = {}
for c in titles:
    w = c.get("want")
    if not w or not w.get("artists"):
        continue
    songs[c["id"]] = {"title": w["title"], "artists": w["artists"], "version": w.get("version")}
keys = sorted(songs)
# A taste: a few favourites get most plays.
favs = keys[:12]
rng.shuffle(favs)

def seg(lid, did, dev, seq, k, t, wall, media, dur, end, ctx, fx, tz=ZONE):
    off = int(datetime.fromtimestamp(t / 1000, ZoneInfo(tz)).utcoffset().total_seconds() // 60)
    return {"v": 1, "lid": lid, "dev": dev, "did": did, "seq": seq, "k": k, "t": t, "tq": 1,
            "tz": tz, "z": off, "wall": wall, "media": media, "dur": dur, "end": end, "ctx": ctx, "fx": fx}

FX_CHOICES = [
    [],
    [],
    [{"s": 800, "p": -300, "b": 0, "r": 40}],     # slowed + reverb
    [{"s": 850, "p": 0, "b": 0, "r": 25}],
    [{"s": 1000, "p": 0, "b": 60, "r": 0}],       # bass
    [{"s": 1250, "p": 200, "b": 0, "r": 0}],      # sped up
]

segments = []
listens = []   # (k, start_ms, wall, media, dur, end) for the Python check
day = datetime(2026, 10, 20, tzinfo=TZ)
end_day = datetime(2026, 12, 20, tzinfo=TZ)
n = 0
while day < end_day:
    if rng.random() < 0.18:       # days off
        day += timedelta(days=1); continue
    sessions = rng.randint(1, 3)
    for _ in range(sessions):
        hour = rng.choice([8, 12, 17, 21, 22, 23, 1])
        t = day.replace(hour=hour, minute=rng.randint(0, 59))
        for _ in range(rng.randint(3, 9)):
            k = rng.choice(favs) if rng.random() < 0.6 else rng.choice(keys)
            dur = rng.randint(140, 260) * 1000
            r = rng.random()
            if r < 0.15:
                wall, end = rng.randint(3, 25) * 1000, "next"        # skip
            elif r < 0.25:
                wall, end = rng.randint(30, 90) * 1000, "next"
            else:
                wall, end = dur, "done"
            fxset = rng.choice(FX_CHOICES) if k not in favs[:2] else [{"s": 800, "p": -300, "b": 0, "r": 40}]
            fx = [dict(b, ms=wall) for b in fxset]
            speed = fxset[0]["s"] / 1000 if fxset else 1
            media = round(wall * speed)
            t_ms = int(t.timestamp() * 1000)
            lid = str(uuid.UUID(int=rng.getrandbits(128)))
            n += 1
            if rng.random() < 0.08 and wall > 60000:
                # Handoff phone → desktop halfway; half of them lost the lid
                # (old client) and rely on the fallback merge.
                a = wall // 2
                lid2 = lid if rng.random() < 0.5 else str(uuid.UUID(int=rng.getrandbits(128)))
                segments.append(seg(lid, "ios00001", "ios", 0, k, t_ms, a, round(a * speed), dur, "handoff", "queue",
                                    [dict(b, ms=a) for b in fxset]))
                segments.append(seg(lid2, "desk0001", "desktop", 0, k, t_ms + a + 4000, wall - a,
                                    round((wall - a) * speed), dur, end, "queue",
                                    [dict(b, ms=wall - a) for b in fxset]))
            else:
                segments.append(seg(lid, "ios00001", "ios", 0, k, t_ms, wall, media, dur, end, "pl", fx))
            listens.append((k, t_ms, wall, media, dur, end))
            t += timedelta(milliseconds=wall + rng.randint(500, 4000))
    day += timedelta(days=1)

# A few short (under 60 s) songs: half played counts as a play.
for i in range(6):
    k = keys[-1 - i]
    t = datetime(2026, 11, 3 + i, 15, 0, tzinfo=TZ)
    t_ms = int(t.timestamp() * 1000)
    wall = 25000 if i % 2 == 0 else 12000
    segments.append(seg(str(uuid.UUID(int=rng.getrandbits(128))), "ios00001", "ios", 0, k, t_ms, wall, wall,
                        40000, "done", "single", []))
    listens.append((k, t_ms, wall, wall, 40000, "done"))

# One removed play (tombstone) on Nov 10: in e and in x.
dead_t = int(datetime(2026, 11, 10, 9, 0, tzinfo=TZ).timestamp() * 1000)
dead = seg("dead-lid", "ios00001", "ios", 0, keys[0], dead_t, 200000, 200000, 200000, "done", "single", [])

docs = {}
for s in segments + [dead]:
    m = datetime.fromtimestamp(s["t"] / 1000, timezone.utc).strftime("%Y-%m")
    docs.setdefault(m, {"id": m, "e": {}, "x": {}})
    docs[m]["e"][f'{s["lid"]}_{s["did"]}_{s["seq"]}'] = s
docs["2026-11"]["x"]["dead-lid_ios00001_0"] = True

# ---- Independent check (Python) ----
def is_play(wall, media, dur):
    return wall >= 30000 or (0 < dur < 60000 and media >= dur / 2)

def period(y, m=None):
    s = datetime(y, m or 1, 1, tzinfo=TZ)
    e = datetime(y + (1 if (m is None or m == 12) else 0), 1 if (m is None or m == 12) else m + 1, 1, tzinfo=TZ)
    return int(s.timestamp() * 1000), int(e.timestamp() * 1000)

def check(y, m=None):
    s, e = period(y, m)
    ps = [l for l in listens if s <= l[1] < e and is_play(l[2], l[3], l[4])]
    ms = sum(l[2] for l in ps)
    days = {datetime.fromtimestamp(l[1] / 1000, TZ).date() for l in ps}
    by = {}
    for l in ps:
        a = by.setdefault(l[0], [0, 0, l[1]]); a[0] += 1; a[1] += l[2]; a[2] = min(a[2], l[1])
    top = sorted(by.items(), key=lambda kv: (-kv[1][0], -kv[1][1], kv[1][2], kv[0]))[0][0]
    skips = sum(1 for l in listens if s <= l[1] < e and l[5] == "next" and l[2] < 30000)
    return {"minutes": ms // 60000, "plays": len(ps), "days": len(days), "skips": skips, "topSong": top,
            "uniqueSongs": len(by)}

out = {
    "_doc": "Generated by ci/gen_plays_sample.py (seeded). Plays docs as stored in Firestore, song metadata, and independent Python checks.",
    "zone": ZONE,
    "songs": songs,
    "merges": {},
    "docs": sorted(docs.values(), key=lambda d: d["id"]),
    "periods": [{"y": 2026, "m": 10}, {"y": 2026, "m": 11}, {"y": 2026, "m": 12}, {"y": 2026}],
    "check": {"2026-11": check(2026, 11), "2026-12": check(2026, 12), "2026": check(2026)},
}
(FIX / "plays-sample.json").write_text(json.dumps(out, ensure_ascii=False, indent=0) + "\n")
print(len(segments), "segments,", len(listens), "listens;", out["check"])
