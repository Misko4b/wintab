#!/usr/bin/env bash
set -euo pipefail

APP_DST="/Applications/WinTab.app"
PLIST_PATH="$HOME/Library/LaunchAgents/com.wintab.app.plist"
LABEL="com.wintab.app"

echo "Stopping WinTab..."
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x WinTab 2>/dev/null || true

echo "Removing LaunchAgent and /Applications/WinTab.app..."
rm -f "$PLIST_PATH"
rm -rf "$APP_DST"

echo "Done. Config (if any) kept at ~/Library/Application Support/WinTab/config.json"
