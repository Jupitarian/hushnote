#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

echo "==> Compiling Hushnote (Release) via Swift Package Manager..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/Hushnote"
APP_DIR="build/Hushnote.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/Hushnote"
chmod +x "$MACOS_DIR/Hushnote"

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleDisplayName</key>
	<string>Hushnote</string>
	<key>CFBundleExecutable</key>
	<string>Hushnote</string>
	<key>CFBundleIdentifier</key>
	<string>com.hushnote.app</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Hushnote</string>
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
	<string>Hushnote uses your Mac camera privately on-device to read your lip movements when Silent Lips mode is selected.</string>
	<key>NSMicrophoneUsageDescription</key>
	<string>Hushnote listens to your Mac microphone so you can whisper and turn it into text privately on-device.</string>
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
echo "    Run Self-Test: \"$MACOS_DIR/Hushnote\" self-test"
