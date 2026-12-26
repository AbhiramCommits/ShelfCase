#!/usr/bin/env bash
# Builds the app for a connected iPhone, points it at the API on this Mac, installs it and opens it.
# Needs Xcode with an Apple ID signed in, Developer Mode on the phone, and both on the same Wi-Fi.
# usage: DEVELOPMENT_TEAM=<team id> [BUNDLE_ID=com.example.shelfcase] scripts/iphone.sh <UDID>
set -euo pipefail
DEVICE="${1:?device UDID, see: xcrun devicectl list devices}"
TEAM="${DEVELOPMENT_TEAM:?team id, see Xcode > Settings > Accounts}"
BUNDLE="${BUNDLE_ID:-com.shelfcase.app}"
API="${API_URL:-http://$(scutil --get LocalHostName).local:4000}"
cd "$(dirname "${BASH_SOURCE[0]}")/../apps/ios"
xcodegen generate -q
xcodebuild build -quiet -project ShelfCase.xcodeproj -scheme ShelfCase -destination "platform=iOS,id=$DEVICE" \
  -derivedDataPath build/device -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
  DEVELOPMENT_TEAM="$TEAM" SHELFCASE_BUNDLE_ID="$BUNDLE" SHELFCASE_API_URL="$API"
xcrun devicectl device install app --device "$DEVICE" build/device/Build/Products/Debug-iphoneos/ShelfCase.app
xcrun devicectl device process launch --terminate-existing --device "$DEVICE" "$BUNDLE"
