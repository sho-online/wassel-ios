#!/bin/bash
set -x
set -o pipefail
echo "== xcodebuild"; xcodebuild -version
echo "== simulators"; xcrun simctl list devices available | head -30
DEV=$(xcrun simctl list devices available | grep -E "iPhone 1[5-9]" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
if [ -z "$DEV" ]; then DEV=$(xcrun simctl list devices available | grep -E "iPhone" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/'); fi
echo "device=$DEV"
xcrun simctl boot "$DEV" || true
xcrun simctl bootstatus "$DEV" -b || true
echo "== test"
xcodebuild test -project Wassel.xcodeproj -scheme Wassel -destination "id=$DEV" -derivedDataPath build CODE_SIGNING_ALLOWED=NO 2>&1 | tail -80
echo "== done"
