#!/bin/bash
# release.sh — build the Mac side into downloadable release assets.
#
#   tools/release.sh [VERSION]     VERSION defaults to "dev"
#
# Output in dist/:
#   GogglesStream.app.zip  the panel app only, ad-hoc signed (needs the runtime
#                          files beside it)
#   SIMG3-macos.zip        runtime bundle: app, sender, goggles binaries,
#                          scripts and licenses; no source code
#
# Needs Xcode command line tools (swiftc) on the machine that packages the
# release.  Users of the assets do not need them: the sender and the app are
# already compiled.  The binaries are arm64, macOS 14+, like the project itself.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
VERSION="${1:-dev}"

echo "== sender (arm64, macos14)"
( cd mac && xcrun swiftc -O -target arm64-apple-macos14.0 -o maccap_vt maccap_vt.swift \
    -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo \
    -framework VideoToolbox -framework CoreImage )

echo "== app (ad-hoc)"
if [ "$VERSION" = "dev" ]; then
    SIGN_IDENTITY=none ui/build.sh
else
    APP_VERSION="$VERSION" SIGN_IDENTITY=none ui/build.sh
fi

DIST="$ROOT/dist"
rm -rf "$DIST"
mkdir -p "$DIST"

echo "== packaging"
ditto -c -k --norsrc --noextattr --keepParent "$ROOT/GogglesStream.app" \
    "$DIST/GogglesStream.app.zip"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

# Runtime-only bundle.  The corresponding source stays in the repository; the
# generated SOURCE.txt points at the exact commit.
mkdir -p "$STAGE/SIMG3/mac" "$STAGE/SIMG3/g3" "$STAGE/SIMG3/tools" "$STAGE/SIMG3/LICENSES" \
         "$STAGE/SIMG3/docs"
cp -p "$ROOT/README.md" "$ROOT/README_RU.md" "$ROOT/LICENSE" "$ROOT/NOTICE" \
      "$ROOT/THIRD_PARTY_NOTICES.md" "$ROOT/mirror.sh" "$STAGE/SIMG3/"
cp -p "$ROOT/docs/screenshot-uncrashed.jpg" "$ROOT/docs/RELEASE_NOTES.md" "$STAGE/SIMG3/docs/"
cp -p "$ROOT/mac/maccap_vt" "$STAGE/SIMG3/mac/maccap_vt"
cp -p "$ROOT/g3/g3live.bin" "$ROOT/g3/libfake_inotify.so" \
      "$ROOT/g3/liblogshim.so" "$ROOT/g3/uialpha" "$STAGE/SIMG3/g3/"
cp -p "$ROOT/tools/enable_adb.py" "$ROOT/tools/requirements.txt" "$STAGE/SIMG3/tools/"
cp -p "$ROOT/LICENSES/GPL-3.0.txt" "$STAGE/SIMG3/LICENSES/"
ditto "$ROOT/GogglesStream.app" "$STAGE/SIMG3/GogglesStream.app"
chmod 644 "$STAGE/SIMG3/README.md" "$STAGE/SIMG3/README_RU.md" \
          "$STAGE/SIMG3/LICENSE" "$STAGE/SIMG3/NOTICE" \
          "$STAGE/SIMG3/THIRD_PARTY_NOTICES.md" \
          "$STAGE/SIMG3/docs/screenshot-uncrashed.jpg" \
          "$STAGE/SIMG3/tools/requirements.txt" \
          "$STAGE/SIMG3/g3/libfake_inotify.so" "$STAGE/SIMG3/g3/liblogshim.so" \
          "$STAGE/SIMG3/LICENSES/GPL-3.0.txt"
chmod 755 "$STAGE/SIMG3/mirror.sh" "$STAGE/SIMG3/tools/enable_adb.py" \
          "$STAGE/SIMG3/g3/g3live.bin" "$STAGE/SIMG3/g3/uialpha" \
          "$STAGE/SIMG3/mac/maccap_vt"

COMMIT="$(git rev-parse HEAD)"
cat > "$STAGE/SIMG3/SOURCE.txt" <<EOF
SIMG3 $VERSION

Build commit: $COMMIT

Corresponding source code:
https://github.com/Masl0v/SIMG3/tree/$COMMIT

License: GNU AGPL v3.0. See LICENSE, NOTICE and THIRD_PARTY_NOTICES.md.
EOF
chmod 644 "$STAGE/SIMG3/SOURCE.txt"

( cd "$STAGE" && ditto -c -k --norsrc --noextattr --keepParent SIMG3 "$DIST/SIMG3-macos.zip" )

ls -lh "$DIST"
