#!/usr/bin/env bash
# Runs the app's unit and UI tests in the simulator against the real API, then exports the screenshots.
# Needs Xcode 16, XcodeGen, Node 22 and a Postgres at DATABASE_URL.   usage: scripts/ui-tests.sh "iPhone 16"
set -euo pipefail
SIM="${1:?simulator name}"
cd "$(dirname "${BASH_SOURCE[0]}")/.."
ROOT="$PWD"
./scripts/start-api.sh
trap 'kill $(cat "$ROOT"/server/var/api.pid "$ROOT"/server/var/proxy.pid)' EXIT
cd apps/ios
xcodegen generate
rm -rf build/tests.xcresult build/attachments build/screenshots
# A simulator that just started builds its photo library on first use, and the picker shows only
# "Loading..." until that is done. Opening Photos once gets it over with before the tests.
xcrun simctl bootstatus "$SIM" -b
xcrun simctl launch "$SIM" com.apple.mobileslideshow
sleep 45
xcrun simctl terminate "$SIM" com.apple.mobileslideshow
status=0
xcodebuild test -project ShelfCase.xcodeproj -scheme ShelfCase -destination "platform=iOS Simulator,name=$SIM" \
  -resultBundlePath build/tests.xcresult CODE_SIGNING_ALLOWED=NO || status=$?
xcrun xcresulttool export attachments --path build/tests.xcresult --output-path build/attachments
mkdir -p build/screenshots
jq -r '.[].attachments[] | [.exportedFileName, .suggestedHumanReadableName] | @tsv' build/attachments/manifest.json |
  while IFS=$'\t' read -r file name; do cp "build/attachments/$file" "build/screenshots/${name%%_*}.${file##*.}"; done
ls build/screenshots
exit "$status"
