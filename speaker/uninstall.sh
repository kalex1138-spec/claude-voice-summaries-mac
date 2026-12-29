#!/bin/zsh
# Stops Claude Speaker and removes it from login items.
LABEL="local.voice.claudespeaker"
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -f "Claude Speaker.app/Contents/MacOS/ClaudeSpeaker" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/Claude Speaker.app"
echo "Claude Speaker removed. You can also delete its entry under Accessibility in System Settings."
