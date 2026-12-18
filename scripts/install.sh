#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="$ROOT/dist/WinTab.app"
APP_DST="/Applications/WinTab.app"
PLIST_PATH="$HOME/Library/LaunchAgents/com.wintab.app.plist"
LABEL="com.wintab.app"

echo "[0/4] Building WinTab.app..."
"$ROOT/scripts/bundle.sh"

echo "[1/4] Stopping any previous WinTab instance..."
pkill -x WinTab 2>/dev/null || true
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true

if pgrep -x AltTab >/dev/null 2>&1; then
    echo "[!] Notice: AltTab is currently running (it intercepts Cmd+Tab too)."
    echo "    Stopping AltTab so WinTab does not conflict with it..."
    pkill -x AltTab 2>/dev/null || true
fi

echo "[2/4] Installing WinTab.app -> $APP_DST"
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"

echo "[3/4] Installing LaunchAgent autostart -> $PLIST_PATH"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_DST}/Contents/MacOS/WinTab</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

echo "[4/4] Loading LaunchAgent and starting WinTab..."
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH" 2>/dev/null || open "$APP_DST"

echo ""
echo "WinTab installed and started!"
echo "First-run permissions:"
echo "  1. System Settings -> Privacy & Security -> Accessibility -> enable WinTab (required)"
echo "  2. System Settings -> Privacy & Security -> Screen & System Audio Recording -> enable WinTab"
echo "     (optional: only for live window thumbnails; or switch to 'Без записи экрана' in the menu bar)"
