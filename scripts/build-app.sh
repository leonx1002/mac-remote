#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WEB_DIR="$ROOT_DIR/web"
HOST_DIR="$ROOT_DIR/host"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$DIST_DIR/MacRemote.app"
BUILD_CONFIG="${MAC_REMOTE_CONFIG:-release}"
DEFAULT_VERSION="$(tr -d '[:space:]' < "$ROOT_DIR/VERSION" 2>/dev/null || echo "2.4.0")"
APP_VERSION="${MAC_REMOTE_VERSION:-$DEFAULT_VERSION}"
BUILD_NUMBER="$(echo "$APP_VERSION" | awk -F. '{ printf "%d", (($1 + 0) * 10000) + (($2 + 0) * 100) + ($3 + 0) }')"

echo "[1/4] Web-Client bauen..."
cd "$WEB_DIR"
if [ ! -d "node_modules" ]; then
  npm install
fi
npm run build

echo "[2/4] macOS Host kompilieren ($BUILD_CONFIG, Universal arm64 + x86_64)..."
cd "$HOST_DIR"
UNIVERSAL="${MAC_REMOTE_UNIVERSAL:-1}"
CAPITALIZED_CONFIG="$(tr '[:lower:]' '[:upper:]' <<< "${BUILD_CONFIG:0:1}")${BUILD_CONFIG:1}"
if [ "$UNIVERSAL" = "1" ]; then
  swift build -c "$BUILD_CONFIG" --arch arm64 --arch x86_64
  BIN_PATH="$HOST_DIR/.build/apple/Products/$CAPITALIZED_CONFIG/MacRemoteHost"
else
  swift build -c "$BUILD_CONFIG"
  BIN_PATH="$HOST_DIR/.build/$BUILD_CONFIG/MacRemoteHost"
fi
WEBRTC_FW="$HOST_DIR/.build/artifacts/webrtc/WebRTC/WebRTC.xcframework/macos-x86_64_arm64/WebRTC.framework"

if [ ! -x "$BIN_PATH" ]; then
  echo "Fehler: Kompilierte Binary nicht gefunden unter $BIN_PATH" >&2
  exit 1
fi

echo "[3/4] MacRemote.app Bundle schnüren..."
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources/web"

cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/MacRemoteHost"
cp -R "$WEBRTC_FW" "$APP_DIR/Contents/Frameworks/WebRTC.framework"
cp -R "$WEB_DIR/dist/." "$APP_DIR/Contents/Resources/web/"
if [ -f "$HOST_DIR/Resources/AppIcon.icns" ]; then
  cp "$HOST_DIR/Resources/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
fi

if ! otool -l "$APP_DIR/Contents/MacOS/MacRemoteHost" | grep -q "@executable_path/../Frameworks"; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_DIR/Contents/MacOS/MacRemoteHost"
fi

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>de</string>
  <key>CFBundleExecutable</key>
  <string>MacRemoteHost</string>
  <key>CFBundleIdentifier</key>
  <string>com.macremote.host</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Mac Remote</string>
  <key>CFBundleDisplayName</key>
  <string>Mac Remote</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Mac Remote benötigt lokalen Netzwerkzugriff für WebRTC-Streaming und die Erkennung im WLAN.</string>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Mac Remote benötigt Zugriff auf die Bildschirmaufnahme, um deinen Mac-Bildschirm mit niedriger Latenz an deine Geräte zu streamen.</string>
</dict>
</plist>
PLIST

echo "[4/4] Bundle signieren..."
SIGN_ID="${MAC_REMOTE_SIGN_IDENTITY:-}"
if [ "${MAC_REMOTE_ADHOC:-0}" = "1" ]; then
  SIGN_ID=""
elif [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/{print $2; exit}')"
fi
if [ -n "$SIGN_ID" ]; then
  echo "Nutze Signing-Zertifikat: $SIGN_ID (TCC-Berechtigungen bleiben über Rebuilds erhalten)"
  codesign --force --deep --sign "$SIGN_ID" --identifier com.macremote.host "$APP_DIR"
else
  echo "Nutze ad-hoc Signatur (für universelle Weitergabe)"
  codesign --force --deep --sign - --identifier com.macremote.host "$APP_DIR"
fi

echo "Fertig: $APP_DIR"

if [ "${MAC_REMOTE_DMG:-0}" = "1" ]; then
  echo "[5/5] DMG-Installer erstellen..."
  DMG_PATH="$DIST_DIR/MacRemote-macOS-Universal.dmg"
  DMG_STAGE="$(mktemp -d)"
  cp -R "$APP_DIR" "$DMG_STAGE/MacRemote.app"
  ln -s /Applications "$DMG_STAGE/Applications"
  rm -f "$DMG_PATH"
  hdiutil create -volname "Mac Remote" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null
  rm -rf "$DMG_STAGE"
  echo "DMG erstellt: $DMG_PATH"
fi
