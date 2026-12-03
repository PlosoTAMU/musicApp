#!/usr/bin/env python3
"""Wait until the app's backfill has given every seeded song a songMeta.
Usage: wait_backfill.py <data-container> [timeout-s]"""
import json, os, sys, time
p = os.path.join(sys.argv[1], "Documents", "downloads.json")
deadline = time.time() + float(sys.argv[2] if len(sys.argv) > 2 else 300)
while time.time() < deadline:
    try:
        d = json.load(open(p))
        n = sum(1 for r in d if r.get("songMeta")); print(f"backfill {n}/{len(d)}", flush=True)
        if d and n == len(d):
            shown = sum(1 for r in d if r["songMeta"]["score"] >= 70)
            checked = sum(1 for r in d if r["songMeta"].get("lrclib") is not None)
            print(f"backfill done: {shown}/{len(d)} shown, {checked} LRCLIB-checked")
            json.dump(d, open(os.environ.get("BACKFILL_OUT", "/dev/null"), "w"), ensure_ascii=False, indent=1)
            sys.exit(0)
    except Exception as e:
        print("waiting:", e, flush=True)
    time.sleep(5)
sys.exit("backfill did not finish")
