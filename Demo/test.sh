#!/bin/bash
# Builds the demo app and runs the package's tests in it. SIMULATOR=<id> picks the simulator (default: the newest iPhone).
# TESTS=HydraDOMTests/DocSamplesTests runs one class. The log goes to Demo/build/test.log.
set -euo pipefail
cd "$(dirname "$0")"
SIM="${SIMULATOR:-$(xcrun simctl list devices available | awk '/^-- iOS/ { ok = ($3 + 0 >= 26.2) } ok && /iPhone/' | grep -oE '[0-9A-F-]{36}' | tail -1 || true)}"
[ -n "$SIM" ] || { echo "No iPhone simulator with iOS 26.2 or later. Add one in Xcode, Settings, Components." >&2; exit 1; }
xcodegen --quiet
mkdir -p build
code=0
xcodebuild -project HydraDOMDemo.xcodeproj -scheme HydraDOMDemo -derivedDataPath build -destination "platform=iOS Simulator,id=$SIM" \
    ARCHS=arm64 ${TESTS:+-only-testing:$TESTS} test > build/test.log 2>&1 || code=$?
grep -E "error:|Test Case .*(passed|failed|skipped)|Executed [0-9]+ tests" build/test.log | sort -u || true
exit $code
