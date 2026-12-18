#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="WinTab"
BUNDLE_ID="com.wintab.app"
VERSION="$(awk -F'"' '/^version =/{print $2; exit}' Cargo.toml)"
DIST_DIR="$ROOT/dist"
APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

echo "[1/4] Building Rust + native macOS release binary..."
cargo build --release

echo "[2/4] Assembling ${APP_NAME}.app bundle (v${VERSION})..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$ROOT/target/release/wintab" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

echo "[3/4] Generating crisp native AppIcon.icns..."
ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT'
import AppKit
import Foundation

let outDir = CommandLine.arguments[1]

func renderIcon(px: Int) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: px, height: px)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px)

    // Rounded squircle background with deep slate-indigo gradient
    let pad = s * 0.08
    let bgRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: s * 0.21, yRadius: s * 0.21)
    let grad = NSGradient(colors: [
        NSColor(srgbRed: 0.10, green: 0.14, blue: 0.24, alpha: 1.0),
        NSColor(srgbRed: 0.06, green: 0.08, blue: 0.14, alpha: 1.0),
    ])!
    grad.draw(in: bgPath, angle: -90)

    NSColor(white: 1.0, alpha: 0.14).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.014)
    bgPath.stroke()

    // Back window card
    let backRect = CGRect(x: s * 0.20, y: s * 0.40, width: s * 0.44, height: s * 0.34)
    let backPath = NSBezierPath(roundedRect: backRect, xRadius: s * 0.05, yRadius: s * 0.05)
    NSColor(srgbRed: 0.22, green: 0.30, blue: 0.46, alpha: 0.85).setFill()
    backPath.fill()
    NSColor(white: 1.0, alpha: 0.22).setStroke()
    backPath.lineWidth = max(1.0, s * 0.015)
    backPath.stroke()

    // Front highlighted window card (electric blue accent)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.025), blur: s * 0.06, color: NSColor(white: 0, alpha: 0.45).cgColor)
    let frontRect = CGRect(x: s * 0.36, y: s * 0.24, width: s * 0.44, height: s * 0.35)
    let frontPath = NSBezierPath(roundedRect: frontRect, xRadius: s * 0.055, yRadius: s * 0.055)
    let cardGrad = NSGradient(colors: [
        NSColor(srgbRed: 0.26, green: 0.62, blue: 1.0, alpha: 1.0),
        NSColor(srgbRed: 0.15, green: 0.45, blue: 0.92, alpha: 1.0),
    ])!
    cardGrad.draw(in: frontPath, angle: -90)
    ctx.restoreGState()

    NSColor(white: 1.0, alpha: 0.65).setStroke()
    frontPath.lineWidth = max(1.0, s * 0.018)
    frontPath.stroke()

    // Minimalist titlebar pill inside front card
    let barRect = CGRect(x: s * 0.42, y: s * 0.49, width: s * 0.32, height: s * 0.036)
    let barPath = NSBezierPath(roundedRect: barRect, xRadius: s * 0.018, yRadius: s * 0.018)
    NSColor(white: 1.0, alpha: 0.90).setFill()
    barPath.fill()

    // Preview content lines
    let boxRect = CGRect(x: s * 0.42, y: s * 0.30, width: s * 0.32, height: s * 0.15)
    let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: s * 0.025, yRadius: s * 0.025)
    NSColor(white: 1.0, alpha: 0.24).setFill()
    boxPath.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let data = renderIcon(px: px)
    try! data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"
rm -rf "$ICONSET_DIR"

echo "[4/4] Signing ${APP_NAME}.app..."
SIGN_ID="${CODESIGN_IDENTITY:--}"
codesign --force --deep --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"

BIN_SIZE="$(ls -lh "$MACOS_DIR/$APP_NAME" | awk '{print $5}')"
echo ""
echo "Done: $APP_DIR (binary: $BIN_SIZE)"
echo "Linked frameworks audit:"
otool -L "$MACOS_DIR/$APP_NAME" | sed 's/^/  /'
