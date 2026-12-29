#!/bin/zsh
# Builds Claude Speaker (menu bar controls + reads Projects and regular chats aloud) and starts it at login.
# Needs: the main install (node install.mjs) and Xcode Command Line Tools (xcode-select --install).
set -e
HERE="${0:A:h}"
APP="$HOME/Applications/Claude Speaker.app"
LABEL="local.voice.claudespeaker"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

command -v swiftc >/dev/null || { echo "swiftc not found. Run: xcode-select --install"; exit 1; }
[[ -x "$HOME/.claude/voice/voice" ]] || { echo "Run 'node install.mjs' from the repo root first."; exit 1; }

mkdir -p "$HOME/.claude/voice/speaker" "$APP/Contents/MacOS" "$HOME/Library/LaunchAgents"
echo "Building..."
swiftc -O -o "$APP/Contents/MacOS/ClaudeSpeaker" "$HERE/ClaudeSpeaker.swift"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Claude Speaker</string>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleExecutable</key><string>ClaudeSpeaker</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PL
codesign --force --deep -s - --identifier "$LABEL" "$APP"

cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-W</string><string>-g</string><string>$APP</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>StandardErrorPath</key><string>$HOME/.claude/voice/speaker/stderr.log</string>
</dict></plist>
PL
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -f "Claude Speaker.app/Contents/MacOS/ClaudeSpeaker" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Claude Speaker is running and will start at login."
echo "Turn it on in System Settings > Privacy & Security > Accessibility so it can read Projects."
echo "(After a rebuild, macOS may ask again: remove the old entry and allow the new one.)"
