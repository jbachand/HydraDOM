#!/bin/bash
# Draws one page with HydraDOM and with WKWebView on the same simulator and saves a picture of each.
#
#   Demo/compare.sh https://example.com                  # a page
#   Demo/compare.sh sample:form                          # a file in HydraDOMDemo/Samples
#   Demo/compare.sh http://localhost:8080/help.html out  # a local server; pictures go to ./out
#
# Needs Xcode with an iOS 26.2 or later simulator, and xcodegen (`brew install xcodegen`).
# SIMULATOR=<name or id> picks the simulator (default: a booted iPhone, else the first available one).
# WAIT=<seconds> is how long a page gets after its load event before its picture (default 5). LOAD=<seconds> is how long to
# wait for that event (default 90). CONFIG=Debug builds Debug (slow scripts).
set -euo pipefail
[ $# -ge 1 ] || { sed -n '2,12p' "$0"; exit 2; }
PAGE="$1"; OUT="${2:-compare}"; CONFIG="${CONFIG:-Release}"; WAIT="${WAIT:-5}"; LOAD="${LOAD:-90}"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
cd "$(dirname "$0")"

SIM="${SIMULATOR:-}"
if [ -z "$SIM" ]; then
    LIST="$(xcrun simctl list devices available | awk '/^-- iOS/ { ok = ($3 + 0 >= 26.2) } ok && /iPhone/')"
    SIM="$(printf '%s\n' "$LIST" | { grep Booted || true; } | head -1 | grep -oE '[0-9A-F-]{36}' || true)"
    [ -n "$SIM" ] || SIM="$(printf '%s\n' "$LIST" | head -1 | grep -oE '[0-9A-F-]{36}' || true)"
    [ -n "$SIM" ] || { echo "No iPhone simulator with iOS 26.2 or later. Add one in Xcode, Settings, Components." >&2; exit 1; }
fi
xcrun simctl bootstatus "$SIM" -b > /dev/null

[ -d HydraDOMDemo.xcodeproj ] && [ HydraDOMDemo.xcodeproj -nt project.yml ] || xcodegen --quiet
echo "Building ($CONFIG)..."
xcodebuild -project HydraDOMDemo.xcodeproj -scheme HydraDOMDemo -configuration "$CONFIG" -derivedDataPath build \
    -destination "generic/platform=iOS Simulator" ARCHS=arm64 build > "$OUT/build.log" 2>&1 \
    || { grep -E 'error:' "$OUT/build.log" | head -20 >&2; echo "The build failed; see $OUT/build.log" >&2; exit 1; }
xcrun simctl install "$SIM" "build/Build/Products/$CONFIG-iphonesimulator/HydraDOMDemo.app"

shoot() {   # engine, picture
    xcrun simctl terminate "$SIM" dev.hydradom.demo > /dev/null 2>&1 || true
    xcrun simctl launch --console-pty "$SIM" dev.hydradom.demo -url "$PAGE" -engine "$1" > "$OUT/$1.log" 2>&1 &
    local pid=$! left="$LOAD"
    until grep -qE '^\[demo\] (loaded|failed)' "$OUT/$1.log" 2> /dev/null; do
        if [ "$left" -le 0 ]; then echo "$1: no load event within $LOAD s; its picture may be incomplete." >&2; MISSED=1; break; fi
        sleep 1; left=$((left - 1))
    done
    if grep '^\[demo\] failed' "$OUT/$1.log" >&2; then MISSED=1; fi
    sleep "$WAIT"
    xcrun simctl io "$SIM" screenshot "$OUT/$2" > /dev/null 2>&1
    xcrun simctl terminate "$SIM" dev.hydradom.demo > /dev/null 2>&1 || true
    wait $pid 2> /dev/null || true
}
MISSED=0
rm -f "$OUT/hydradom.png" "$OUT/webview.png"
shoot hydradom hydradom.png
shoot webview webview.png
grep '^\[demo\]' "$OUT/hydradom.log" | tr -d '\r' || true
echo "Pictures: $OUT/hydradom.png and $OUT/webview.png"
exit $MISSED
