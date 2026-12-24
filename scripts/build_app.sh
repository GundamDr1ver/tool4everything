#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> [1/5] Compiling Tool4Everything (Release)..."
swift build -c release

BIN_PATH="$ROOT_DIR/.build/release/Tool4Everything"
APP_NAME="Tool4Everything.app"
STAGE_DIR="$(mktemp -d /tmp/t4e_pkg.XXXXXX)"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/$APP_NAME"
DIST_APP="$ROOT_DIR/dist/$APP_NAME"
INSTALL_DIR="$HOME/Applications"
INSTALLED_APP="$INSTALL_DIR/$APP_NAME"

echo "==> [2/5] Packaging $APP_NAME..."
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/Tool4Everything"
chmod +x "$STAGE_APP/Contents/MacOS/Tool4Everything"

# Generate native macOS app icon (.icns) via Swift CoreGraphics + iconutil
ICON_TMP="$(mktemp -d)"
ICONSET_DIR="$ICON_TMP/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"

swift - "$ICONSET_DIR" <<'SWIFT_ICON'
import AppKit
import CoreGraphics
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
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
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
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
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let size = CGFloat(px)
    let inset = size * 0.09
    let rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = rect.width * 0.225
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

    let grad = NSGradient(colors: [
        NSColor(calibratedRed: 0.11, green: 0.46, blue: 0.96, alpha: 1.0),
        NSColor(calibratedRed: 0.07, green: 0.24, blue: 0.68, alpha: 1.0)
    ])!
    grad.draw(in: path, angle: -55)

    if let sym = NSImage(systemSymbolName: "wrench.and.screwdriver.fill", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: size * 0.44, weight: .bold)
            .applying(.init(hierarchicalColor: .white))
        if let configured = sym.withSymbolConfiguration(cfg) {
            let symSize = configured.size
            let drawRect = NSRect(
                x: (size - symSize.width) / 2,
                y: (size - symSize.height) / 2,
                width: symSize.width,
                height: symSize.height
            )
            configured.draw(in: drawRect)
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    if let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: outDir.appendingPathComponent(name))
    }
}
SWIFT_ICON

iconutil -c icns "$ICONSET_DIR" -o "$STAGE_APP/Contents/Resources/AppIcon.icns" || true
rm -rf "$ICON_TMP"

cat > "$STAGE_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleDisplayName</key>
	<string>Tool4Everything</string>
	<key>CFBundleExecutable</key>
	<string>Tool4Everything</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>com.tool4everything.app</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>Tool4Everything</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
</dict>
</plist>
PLIST

echo "==> [3/5] Signing $APP_NAME..."
xattr -cr "$STAGE_APP"
codesign --force --deep --sign - "$STAGE_APP"

echo "==> [4/5] Installing to $INSTALLED_APP..."
mkdir -p "$INSTALL_DIR" "$ROOT_DIR/dist"
rm -rf "$INSTALLED_APP" "$DIST_APP"
ditto --noextattr "$STAGE_APP" "$INSTALLED_APP"
xattr -cr "$INSTALLED_APP"
codesign --force --deep --sign - "$INSTALLED_APP"
ditto --noextattr "$STAGE_APP" "$DIST_APP"

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
  "$LSREGISTER" -f "$INSTALLED_APP" >/dev/null 2>&1 || true
fi

echo "==> [5/5] Registering Finder Quick Actions in ~/Library/Services..."
"$INSTALLED_APP/Contents/MacOS/Tool4Everything" \
  --install-services \
  --app-bin "$INSTALLED_APP/Contents/MacOS/Tool4Everything"

echo "==> Build & installation complete!"
