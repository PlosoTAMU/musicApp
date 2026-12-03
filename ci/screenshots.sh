#!/bin/bash
# Real app, real data path: seed the simulator container with the library
# fixture, let the app's own backfill guess titles, then launch once per
# screen in ci/screens.txt and save a screenshot. -PulsorScreen <name> is a
# DEBUG-only launch argument that opens that screen (ContentView).
set -uo pipefail
APP="$1"; UDID="$2"; OUT="$3"
BUNDLE=com.ploso.musicApp
mkdir -p "$OUT"
[ -d "$APP" ] || { echo "::error::no app at $APP (build failed?)"; exit 1; }
# The unit-test step runs on clones and can leave this device shut down.
xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b || { echo "::error::simulator did not boot"; exit 1; }
xcrun simctl install "$UDID" "$APP"
# Launch once so the data container exists where the app will look for it,
# then seed that container (seeding before the first launch left the app on
# an empty library on the iOS 26 simulator).
xcrun simctl launch "$UDID" "$BUNDLE" >/dev/null; sleep 6
xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
DATA=$(xcrun simctl get_app_container "$UDID" "$BUNDLE" data)
echo "data container: $DATA"; ls "$DATA/Documents" 2>/dev/null | head
python3 - <<'PY'
import wave
w = wave.open("/tmp/silence.wav", "wb"); w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)
w.writeframes(b"\0" * 44100 * 4 * 240); w.close()   # 4 min: playback must outlast the shot
PY
afconvert -f m4af -d aac /tmp/silence.wav /tmp/silence.m4a
python3 ci/seed_ios.py "$DATA" /tmp/silence.m4a
# Stats screens read this play history (DebugScreens, DEBUG builds only).
cp musicAppTests/Fixtures/plays-sample.json "$DATA/Documents/plays-sample.json"
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
xcrun simctl ui "$UDID" appearance dark
# Warm launch: runs the song-title backfill against live LRCLIB.
xcrun simctl launch "$UDID" "$BUNDLE"
sleep 8; python3 -c "import json,sys;d=json.load(open(sys.argv[1]));print('downloads.json records:',len(d))" "$DATA/Documents/downloads.json" || true
BACKFILL_OUT="$OUT/backfill.json" python3 ci/wait_backfill.py "$DATA" 420 || echo "::warning::backfill incomplete"
grep -v '^\s*#' ci/screens.txt | while read -r name args; do
  [ -z "$name" ] && continue
  xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
  # shellcheck disable=SC2086
  xcrun simctl launch "$UDID" "$BUNDLE" -PulsorScreen "$name" $args
  sleep "${SHOT_WAIT:-8}"
  xcrun simctl io "$UDID" screenshot "$OUT/$name.png"
  echo "shot $name"
done
xcrun simctl spawn "$UDID" log show --last 15m --predicate 'process == "Pulsor"' --style compact > "$OUT/app-log.txt" 2>/dev/null || true
# An empty or missing screenshot means the run is not reviewable: fail.
bad=0
grep -v '^\s*#' ci/screens.txt | while read -r name _; do [ -z "$name" ] || [ -s "$OUT/$name.png" ] || { echo "::error::no screenshot for $name"; exit 1; }; done || bad=1
exit $bad

