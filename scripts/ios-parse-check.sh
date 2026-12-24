#!/usr/bin/env bash
#
# Syntax-checks every iOS app source without Xcode.
#
# The Command Line Tools cannot build the app: they lack the iOS SDK and the SwiftData macros. Parsing needs
# neither and still finds syntax errors. CI builds and tests the app with Xcode.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$REPO_ROOT/apps/ios/ShelfCase"

SDK_PATH="${SDK_PATH:-$(xcrun --show-sdk-path --sdk macosx 2>/dev/null || true)}"
if [[ -z "$SDK_PATH" || ! -d "$SDK_PATH" ]]; then
  SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"
  if [[ ! -d "$SDK_PATH" ]]; then
    SDK_PATH="$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk 2>/dev/null | tail -1)"
  fi
fi
if [[ -z "$SDK_PATH" || ! -d "$SDK_PATH" ]]; then
  echo "!! no macOS SDK found" >&2
  exit 1
fi

FILES=()
while IFS= read -r file; do FILES+=("$file"); done < <(find "$APP_DIR" -name "*.swift" | sort)

if [[ ${#FILES[@]} -eq 0 ]]; then
  echo "!! no Swift sources under $APP_DIR" >&2
  exit 1
fi

echo "==> swift-frontend -parse over ${#FILES[@]} app source file(s)"
echo "==> SDK: $SDK_PATH"
echo

swiftc -parse -sdk "$SDK_PATH" -target arm64-apple-macos14.0 "${FILES[@]}"

echo "✔ all ${#FILES[@]} app source file(s) parse cleanly"
