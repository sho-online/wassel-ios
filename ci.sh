#!/bin/bash
# Runs on a macOS GitHub runner: boot an iPhone simulator, build the app, launch it
# by hand and photograph it, dump the app's own log and any crash report, then run
# the UI test. Every image is uploaded to the worker, so nothing depends on the
# runner surviving.
set -x
set -o pipefail

BASE="https://wassel.nada3tia-1100.workers.dev"

echo "== xcodebuild"; xcodebuild -version
echo "== simulators"; xcrun simctl list devices available | head -40

DEV=$(xcrun simctl list devices available | grep -E "iPhone 1[5-9]" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
if [ -z "$DEV" ]; then
  DEV=$(xcrun simctl list devices available | grep -E "iPhone" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
fi
echo "device=$DEV"
xcrun simctl boot "$DEV" || true
xcrun simctl bootstatus "$DEV" -b || true

upload () { # local-file remote-name
  python3 - "$1" "$2" <<'PY' || true
import sys, urllib.request
p, name = sys.argv[1], sys.argv[2]
data = open(p, 'rb').read()
url = "https://wassel.nada3tia-1100.workers.dev/api/shot?code=SIMTEST1&name=" + name
try:
    r = urllib.request.urlopen(urllib.request.Request(url, data=data, headers={'content-type': 'image/png'}, method='POST'), timeout=40)
    print('uploaded', name, r.read()[:100])
except Exception as e:
    print('upload failed', name, e)
PY
}

push_log () { # local-file label
  python3 - "$1" "$2" <<'PY' || true
import sys, urllib.request
p, label = sys.argv[1], sys.argv[2]
try:
    data = open(p, 'rb').read()
except Exception as e:
    print('no file', p, e); sys.exit(0)
url = "https://wassel.nada3tia-1100.workers.dev/api/log?code=SIMTEST1"
body = ("--- %s ---\n" % label).encode() + data
try:
    r = urllib.request.urlopen(urllib.request.Request(url, data=body, headers={'content-type': 'text/plain; charset=utf-8'}, method='POST'), timeout=40)
    print('pushed log', label, r.read()[:80])
except Exception as e:
    print('log push failed', label, e)
PY
}

echo "== build (plain, so the app exists before any test)"
xcodebuild build -project Wassel.xcodeproj -scheme Wassel -destination "id=$DEV" -derivedDataPath build CODE_SIGNING_ALLOWED=NO 2>&1 | tail -30
APP="build/Build/Products/Debug-iphonesimulator/Wassel.app"
ls -l "$APP" || true

echo "== install and launch by hand"
xcrun simctl install "$DEV" "$APP" || true
xcrun simctl launch "$DEV" com.wassel.native -wassel.code SIMTEST1 || true
sleep 8
xcrun simctl io "$DEV" screenshot /tmp/launch1.png || true
upload /tmp/launch1.png launch1
sleep 7
xcrun simctl io "$DEV" screenshot /tmp/launch2.png || true
upload /tmp/launch2.png launch2

echo "== the app's own log"
CONT=$(xcrun simctl get_app_container "$DEV" com.wassel.native data 2>/dev/null || true)
echo "container=$CONT"
if [ -n "$CONT" ] && [ -f "$CONT/Documents/wassel.log" ]; then
  echo "---- wassel.log ----"
  tail -c 6000 "$CONT/Documents/wassel.log"
  echo "---- end wassel.log ----"
  push_log "$CONT/Documents/wassel.log" "app log after manual launch"
else
  echo "no wassel.log in the container"
fi

echo "== unified log for the app"
xcrun simctl spawn "$DEV" log show --last 4m --predicate 'processImagePath CONTAINS "Wassel"' 2>/dev/null | tail -120 || true

echo "== crash reports"
ls -t ~/Library/Logs/DiagnosticReports/ 2>/dev/null | head -10 || true
CRASHDUMP=/tmp/crash.txt
: > "$CRASHDUMP"
for f in $(ls -t ~/Library/Logs/DiagnosticReports/*.ips 2>/dev/null | head -3); do
  echo "---- $f ----" >> "$CRASHDUMP"
  head -c 6000 "$f" >> "$CRASHDUMP"
  echo >> "$CRASHDUMP"
done
cat "$CRASHDUMP" | head -200
push_log "$CRASHDUMP" "crash reports"

echo "== UI test"
xcodebuild test -project Wassel.xcodeproj -scheme Wassel -destination "id=$DEV" -derivedDataPath build CODE_SIGNING_ALLOWED=NO 2>&1 | tail -140

echo "== the app's log after the test"
CONT2=$(xcrun simctl get_app_container "$DEV" com.wassel.native data 2>/dev/null || true)
if [ -n "$CONT2" ] && [ -f "$CONT2/Documents/wassel.log" ]; then
  tail -c 6000 "$CONT2/Documents/wassel.log"
  push_log "$CONT2/Documents/wassel.log" "app log after the UI test"
fi

echo "== done"
