#!/bin/sh
# Release build of CoreM1.xcodeproj (the self-test runs as a build phase), copied to ./CoreM1.app.
set -e
cd "$(dirname "$0")"
xcodebuild -project CoreM1.xcodeproj -target CoreM1 -configuration Release -quiet
rm -rf CoreM1.app
ditto build/Release/CoreM1.app CoreM1.app
# A stable signature keeps the Input Monitoring grant (needed for Bluetooth) across rebuilds; ad-hoc changes every build.
id="${CODESIGN_IDENTITY:-Apple Development: Harsh Anand}"
codesign -fs "$id" CoreM1.app 2>/dev/null || {
    echo "warning: no '$id' certificate, signing ad-hoc: re-grant Input Monitoring after each build" >&2
    codesign -fs - CoreM1.app
}
echo "built CoreM1.app"
