#!/usr/bin/env python3
"""Seed the simulator app container with the real library titles from
musicAppTests/Fixtures/song-titles.json: downloads.json (no songMeta, so the
app's backfill runs exactly as on an upgraded phone), a short silent .m4a per
song and its YouTube thumbnail. Usage: seed_ios.py <data-container> <silent.m4a>"""
import json, os, shutil, sys, urllib.request, uuid, concurrent.futures as cf

root, silent = sys.argv[1], sys.argv[2]
docs = os.path.join(root, "Documents")
music, thumbs = os.path.join(docs, "Music"), os.path.join(docs, "Thumbnails")
os.makedirs(music, exist_ok=True); os.makedirs(thumbs, exist_ok=True)
fx = json.load(open("musicAppTests/Fixtures/song-titles.json", encoding="utf-8"))

def thumb(vid):
    dst = os.path.join(thumbs, f"{vid}.jpg")
    for q in ("maxresdefault", "hqdefault"):
        try:
            data = urllib.request.urlopen(f"https://i.ytimg.com/vi/{vid}/{q}.jpg", timeout=15).read()
            if len(data) > 5000:
                open(dst, "wb").write(data); return True
        except Exception:
            pass
    return False

with cf.ThreadPoolExecutor(16) as ex:
    got = sum(ex.map(thumb, [c["id"] for c in fx]))
records = []
for c in fx:
    fn = f"{c['id']}.m4a"
    shutil.copy(silent, os.path.join(music, fn))
    records.append({
        "id": str(uuid.uuid5(uuid.NAMESPACE_URL, c["id"])).upper(),
        "name": c["raw"],
        # JSONEncoder writes a URL as a plain string; the {"relative": ...}
        # keyed form failed to decode and the app loaded an empty library.
        "url": "file://" + os.path.join(music, fn),
        "thumbnailPath": f"{c['id']}.jpg",
        "videoID": c["id"],
        "source": "youtube",
        "originalURL": f"https://www.youtube.com/watch?v={c['id']}",
        "pendingDeletion": False,
    })
json.dump(records, open(os.path.join(docs, "downloads.json"), "w"))
print(f"seeded {len(records)} songs, {got} thumbnails")
