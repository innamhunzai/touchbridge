#!/bin/bash
# Builds the touchbridge CLI and Touchbridge.app (universal: Apple Silicon + Intel)
# and packages the app into a disk image.
#
#   ./build.sh                      unsigned build (ad-hoc signature)
#
# Signed and notarized build (needs an Apple Developer account):
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=touchbridge-notary ./build.sh
#
# Create the notary profile once with:
#   xcrun notarytool store-credentials touchbridge-notary \
#       --apple-id you@example.com --team-id TEAMID --password <app-specific password>
#
# Output goes to build/: touchbridge, Touchbridge.app, Touchbridge-<version>.dmg

set -euo pipefail
cd "$(dirname "$0")"

VERSION=$(sed -n 's/^let touchbridgeVersion = "\(.*\)"/\1/p' Sources/Engine/Engine.swift)
MIN_MACOS=13.0
BUILD=build
APP="$BUILD/Touchbridge.app"
DMG="$BUILD/Touchbridge-$VERSION.dmg"
SWIFTFLAGS=(-O -swift-version 5)

echo "==> Building touchbridge $VERSION"
rm -rf "$BUILD"
mkdir -p "$BUILD/obj"

for arch in arm64 x86_64; do
    target="$arch-apple-macos$MIN_MACOS"
    swiftc "${SWIFTFLAGS[@]}" -target "$target" \
        Sources/Engine/Engine.swift Sources/CLI/main.swift -o "$BUILD/obj/touchbridge-$arch"
    swiftc "${SWIFTFLAGS[@]}" -target "$target" \
        Sources/Engine/Engine.swift Sources/App/main.swift -o "$BUILD/obj/Touchbridge-$arch"
done

lipo -create "$BUILD/obj/touchbridge-arm64" "$BUILD/obj/touchbridge-x86_64" -output "$BUILD/touchbridge"

echo "==> Assembling Touchbridge.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "$BUILD/obj/Touchbridge-arm64" "$BUILD/obj/Touchbridge-x86_64" -output "$APP/Contents/MacOS/Touchbridge"
sed "s/__VERSION__/$VERSION/g" packaging/Info.plist > "$APP/Contents/Info.plist"
cp packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

echo "==> Signing"
if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$BUILD/touchbridge"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
else
    echo "    SIGN_IDENTITY not set: ad-hoc signing (users will need 'Open Anyway')"
    codesign --force --sign - "$BUILD/touchbridge"
    codesign --force --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"

echo "==> Creating $DMG"
STAGE="$BUILD/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    cp "packaging/Read Me First.txt" "$STAGE/"
fi
hdiutil create -quiet -volname "Touchbridge" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE" "$BUILD/obj"

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        echo "==> Notarizing (this can take a few minutes)"
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$DMG"
    fi
fi

shasum -a 256 "$DMG"
echo "==> Done: $DMG"
