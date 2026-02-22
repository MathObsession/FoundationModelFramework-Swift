#!/bin/zsh
set -euo pipefail

APP_NAME="FoundationChatBotApp"
BUNDLE_NAME="${APP_NAME}.app"
BUILD_BIN=".build/arm64-apple-macosx/debug/${APP_NAME}"

swift build

if [[ ! -f "${BUILD_BIN}" ]]; then
  echo "Built binary not found at: ${BUILD_BIN}"
  exit 1
fi

rm -rf "${BUNDLE_NAME}"
mkdir -p "${BUNDLE_NAME}/Contents/MacOS"
mkdir -p "${BUNDLE_NAME}/Contents/Resources"

cp "${BUILD_BIN}" "${BUNDLE_NAME}/Contents/MacOS/${APP_NAME}"

cat > "${BUNDLE_NAME}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Foundation Voice Assistant</string>
  <key>CFBundleDisplayName</key>
  <string>Foundation Voice Assistant</string>
  <key>CFBundleIdentifier</key>
  <string>com.local.foundationchatbot.voiceassistant</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleExecutable</key>
  <string>FoundationChatBotApp</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>16.0</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>This app needs microphone access to transcribe your voice.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>This app uses Speech Recognition to convert your voice into text.</string>
  <key>NSCameraUsageDescription</key>
  <string>This app shows a small camera preview.</string>
</dict>
</plist>
PLIST

# Ad-hoc sign so TCC is happier with permissions.
/usr/bin/codesign --force --deep --sign - "${BUNDLE_NAME}"

echo "Built: ${BUNDLE_NAME}"
echo "Launching…"
open "${BUNDLE_NAME}"
