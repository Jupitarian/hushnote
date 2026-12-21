#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

echo "==> Compiling Subvox (Release) via Swift Package Manager..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/Subvox"
APP_DIR="build/Subvox.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/Subvox"
chmod +x "$MACOS_DIR/Subvox"

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Subvox</string>
	<key>CFBundleExecutable</key>
	<string>Subvox</string>
	<key>CFBundleIdentifier</key>
	<string>com.subvox.whisper</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Subvox</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.productivity</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSCameraUsageDescription</key>
	<string>Subvox uses your Mac camera privately on-device to read your lip movements when Silent Lips mode is selected.</string>
	<key>NSMicrophoneUsageDescription</key>
	<string>Subvox listens to your Mac microphone so you can whisper and turn it into text privately on-device.</string>
	<key>NSSpeechRecognitionUsageDescription</key>
	<string>Subvox transcribes your whispered speech privately on-device.</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
EOF

echo "==> Ad-hoc code signing $APP_DIR..."
codesign --force --deep --sign - "$APP_DIR"

echo "==> Built successfully: $APP_DIR"
echo "    Run GUI:       open \"$APP_DIR\""
echo "    Run Self-Test: \"$MACOS_DIR/Subvox\" self-test"
