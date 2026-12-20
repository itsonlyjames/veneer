#!/bin/zsh
# Builds Veneer.app with plain swiftc: no Xcode project, no dependencies.
#   ./build.sh            fast dev build (this Mac's architecture)
#   ./build.sh release    universal (Apple Silicon + Intel) build plus dist/Veneer-<version>.dmg
#   ./build.sh install    release build, installed to /Applications and launched
#
# Signing (optional; the default is ad-hoc, which runs on this Mac but trips Gatekeeper elsewhere):
#   SIGN_ID="Developer ID Application: Name (TEAMID)"   signs the app and DMG with the hardened runtime
#   NOTARY_PROFILE=veneer                               also notarizes and staples the DMG (release/install)
# See docs/RELEASING.md for the one-time setup.
set -euo pipefail
cd "${0:A:h}"
MODE=${1:-dev}
VERSION=0.1
SIGN_ID=${SIGN_ID:-}
NOTARY_PROFILE=${NOTARY_PROFILE:-}
if [[ -n $NOTARY_PROFILE && -z $SIGN_ID ]]; then echo "NOTARY_PROFILE needs SIGN_ID (a Developer ID Application identity)" >&2; exit 1; fi
APP=build/Veneer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

FLAGS=(-O -wmo -swift-version 5 -Xlinker -dead_strip -Xlinker -x)
if [[ $MODE == dev ]]; then
  swiftc $FLAGS -target arm64-apple-macos14.0 Sources/*.swift -o "$APP/Contents/MacOS/Veneer"
else
  swiftc $FLAGS -target arm64-apple-macos14.0  Sources/*.swift -o build/Veneer-arm64
  swiftc $FLAGS -target x86_64-apple-macos14.0 Sources/*.swift -o build/Veneer-x86_64
  lipo -create build/Veneer-arm64 build/Veneer-x86_64 -output "$APP/Contents/MacOS/Veneer"
  rm build/Veneer-arm64 build/Veneer-x86_64
fi
strip -x "$APP/Contents/MacOS/Veneer" 2>/dev/null || true

cp Resources/Shaders.metal Resources/Veneer.icns "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.itsonlyjames.veneer</string>
  <key>CFBundleName</key><string>Veneer</string>
  <key>CFBundleDisplayName</key><string>Veneer</string>
  <key>CFBundleExecutable</key><string>Veneer</string>
  <key>CFBundleIconFile</key><string>Veneer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSHumanReadableCopyright</key><string>Veneer. Free and open.</string>
  <key>CFBundleDocumentTypes</key><array>
    <dict><key>CFBundleTypeName</key><string>Image</string><key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string><key>LSItemContentTypes</key><array><string>public.image</string></array></dict>
    <dict><key>CFBundleTypeName</key><string>Movie</string><key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string><key>LSItemContentTypes</key><array><string>public.movie</string></array></dict>
  </array>
</dict></plist>
PLIST
if [[ -n $SIGN_ID ]]; then
  codesign --force --options runtime --timestamp --sign "$SIGN_ID" "$APP"
  codesign --verify --strict --verbose=1 "$APP"
else
  codesign --force --sign - --timestamp=none "$APP"
fi
echo "Built $APP ($(du -sh "$APP" | cut -f1), $(lipo -archs "$APP/Contents/MacOS/Veneer"))"

if [[ $MODE != dev ]]; then
  mkdir -p dist
  STAGE=$(mktemp -d)
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  rm -f "dist/Veneer-$VERSION.dmg"
  hdiutil create -quiet -volname "Veneer $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO "dist/Veneer-$VERSION.dmg"
  rm -rf "$STAGE"
  DMG="dist/Veneer-$VERSION.dmg"
  if [[ -n $SIGN_ID ]]; then
    codesign --force --timestamp --sign "$SIGN_ID" "$DMG"
  fi
  if [[ -n $NOTARY_PROFILE ]]; then
    echo "Notarizing $DMG (usually a few minutes)…"
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  fi
  (cd dist && shasum -a 256 "Veneer-$VERSION.dmg" | tee "Veneer-$VERSION.dmg.sha256")
  echo "Packaged $DMG ($(du -h "$DMG" | cut -f1))"
fi

if [[ $MODE == install ]]; then
  for id in io.github.itsonlyjames.veneer local.veneer; do osascript -e "quit app id \"$id\"" 2>/dev/null || true; done
  sleep 1
  rm -rf /Applications/Veneer.app
  cp -R "$APP" /Applications/
  open /Applications/Veneer.app
  echo "Installed /Applications/Veneer.app"
fi
