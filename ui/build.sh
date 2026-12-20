#!/bin/bash
# build.sh — compile StreamPanel.swift into ../GogglesStream.app
#
# The app is signed with a stable identity when one exists: macOS ties the
# Screen Recording permission to the code signature, and an ad-hoc signature
# gets a new cdhash on every build (the permission would be asked again).
set -euo pipefail
cd "$(dirname "$0")"

ROOT="$(cd .. && pwd)"
APP="$ROOT/GogglesStream.app"
echo "== target: $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp "$ROOT/LICENSE" "$ROOT/NOTICE" "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/"
mkdir -p "$APP/Contents/Resources/LICENSES"
cp "$ROOT/LICENSES/"* "$APP/Contents/Resources/LICENSES/"
if [ -n "${APP_VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" \
        "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_VERSION" \
        "$APP/Contents/Info.plist"
fi

echo "== compiling"
swiftc -swift-version 5 -parse-as-library -O \
    -target arm64-apple-macos14.0 \
    StreamPanel.swift \
    -o "$APP/Contents/MacOS/StreamPanel"

# SIGN_IDENTITY: "auto" (default) uses an Apple Development identity when one
# exists; "none" forces an ad-hoc signature (used for release builds).
SIGN_IDENTITY="${SIGN_IDENTITY:-auto}"
if [ "$SIGN_IDENTITY" = "none" ]; then
    IDENTITY=""
elif [ "$SIGN_IDENTITY" != "auto" ]; then
    IDENTITY="$SIGN_IDENTITY"
else
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Apple Development/{print $2; exit}')"
fi
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" "$APP" >/dev/null 2>&1
    echo "== signed: $IDENTITY"
else
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
    echo "== signed: ad-hoc (permission may be asked again after each build)"
fi
