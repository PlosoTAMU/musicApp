#!/bin/bash
# Launch the built app once per screen listed in ci/screens.txt and save a
# simulator screenshot. The app reads -PulsorScreen <name> (DEBUG only) and
# shows that screen with fixture data instead of the real library.
set -uo pipefail
APP="$1"; UDID="$2"; OUT="$3"
BUNDLE=com.ploso.musicApp
mkdir -p "$OUT"
xcrun simctl install "$UDID" "$APP"
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
grep -v '^\s*#' ci/screens.txt | while read -r name args; do
  [ -z "$name" ] && continue
  for appearance in dark; do
    xcrun simctl ui "$UDID" appearance "$appearance"
    xcrun simctl terminate "$UDID" "$BUNDLE" >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    xcrun simctl launch "$UDID" "$BUNDLE" -PulsorScreen "$name" $args
    sleep "${SHOT_WAIT:-6}"
    xcrun simctl io "$UDID" screenshot "$OUT/$name.png"
    echo "shot $name"
  done
done
xcrun simctl spawn "$UDID" log show --last 10m --predicate 'process == "Pulsor"' --style compact > "$OUT/app-log.txt" 2>/dev/null || true
