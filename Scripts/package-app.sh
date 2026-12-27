#!/bin/zsh
set -euo pipefail

# Build a universal Release DiskShelf.app and DMG/ZIP in dist/.
# Optional environment variables:
#   VERSION=1.0.0
#   MACOS_SIGNING_IDENTITY="Developer ID Application: ..." (default "-" ad-hoc)
#   APPLE_ID, APPLE_TEAM_ID, APPLE_APP_SPECIFIC_PASSWORD (for notarization when signing)
#   SKIP_BUILD=1 (reuse existing .build output)

cd "$(dirname "$0")/.."
ROOT="$PWD"
VERSION="${VERSION:-1.0.0}"
BUNDLE_ID="com.ionutale.DiskShelf"
DIST="$ROOT/dist"
APP="$DIST/DiskShelf.app"
SIGN_IDENTITY="${MACOS_SIGNING_IDENTITY:--}"
SKIP_BUILD="${SKIP_BUILD:-0}"

if [[ "$SKIP_BUILD" != "1" ]]; then
  echo "==> Building universal Release binary (arm64 + x86_64)"
  swift build -c release --arch arm64 --arch x86_64
fi

BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
BIN="$BIN_DIR/DiskShelf"
if [[ ! -x "$BIN" ]]; then
  echo "error: binary not found at $BIN" >&2
  exit 1
fi

echo "==> Assembling $APP"
rm -rf "$DIST"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DiskShelf"
chmod +x "$APP/Contents/MacOS/DiskShelf"

if [[ -f "$ROOT/Assets/AppIcon.icns" ]]; then
  cp "$ROOT/Assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>DiskShelf</string>
    <key>CFBundleExecutable</key>
    <string>DiskShelf</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DiskShelf</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

if [[ -f "$ROOT/README.md" ]]; then
  cp "$ROOT/README.md" "$APP/Contents/Resources/README.md"
fi
if [[ -f "$ROOT/LICENSE" ]]; then
  cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE"
fi

echo "==> Signing with identity: $SIGN_IDENTITY"
codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "WARNING: ad-hoc signed build (not Developer ID signed, not notarized); for local testing only." >&2
elif [[ -z "${APPLE_ID:-}" || -z "${APPLE_TEAM_ID:-}" || -z "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
  echo "WARNING: Developer ID signed but notarization credentials are incomplete; skipping notarization." >&2
fi

if [[ "$SIGN_IDENTITY" != "-" && -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
  echo "==> Notarizing app"
  NOTARIZE_ZIP="$DIST/DiskShelf-notarize.zip"
  ditto -c -k --keepParent "$APP" "$NOTARIZE_ZIP"
  xcrun notarytool submit "$NOTARIZE_ZIP" \
    --apple-id "$APPLE_ID" \
    --team-id "$APPLE_TEAM_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" \
    --wait
  xcrun stapler staple "$APP"
  rm -f "$NOTARIZE_ZIP"
fi

echo "==> Packaging ZIP and DMG"
ZIP="$DIST/DiskShelf-$VERSION.zip"
DMG="$DIST/DiskShelf-$VERSION.dmg"
ditto -c -k --keepParent "$APP" "$ZIP"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "DiskShelf" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null

if [[ "$SIGN_IDENTITY" != "-" && -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
  echo "==> Notarizing DMG"
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
  xcrun notarytool submit "$DMG" \
    --apple-id "$APPLE_ID" \
    --team-id "$APPLE_TEAM_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" \
    --wait
  xcrun stapler staple "$DMG"
fi

echo "==> Checksums"
( cd "$DIST" && shasum -a 256 "$(basename "$ZIP")" "$(basename "$DMG")" > SHA256SUMS.txt && cat SHA256SUMS.txt )

echo "==> Verifying universal slices"
lipo -archs "$APP/Contents/MacOS/DiskShelf"
for arch in arm64 x86_64; do
  if ! lipo -archs "$APP/Contents/MacOS/DiskShelf" | grep -qw "$arch"; then
    echo "error: missing $arch slice" >&2
    exit 1
  fi
done
echo "Built: $APP"
echo "Artifacts: $ZIP $DMG"
