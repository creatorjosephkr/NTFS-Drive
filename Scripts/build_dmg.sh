#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0}"
APP_PATH="$ROOT_DIR/build/NTFSDrive.app"
DMG_OUT="$ROOT_DIR/build/NTFS-Drive-${VERSION}-macOS.dmg"
VOL_NAME="NTFS Drive ${VERSION}"
WORK_DIR="${TMPDIR:-/tmp}/ntfsdrive_dmg_build"

if [ ! -d "$APP_PATH" ]; then
  echo "Error: $APP_PATH not found. Build NTFSDriveApp first." >&2
  exit 1
fi

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/stage/.background"

# 1. Generate clean Light-Theme DMG background (640x400 @2x = 1280x800, 72dpi -> 640x400 pt)
cat << 'SWIFT' > "$WORK_DIR/gen_bg.swift"
import AppKit
import CoreGraphics

let version = CommandLine.arguments[1]
let outPath = CommandLine.arguments[2]

let w: CGFloat = 640
let h: CGFloat = 400
let scale: CGFloat = 2

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(w * scale),
    pixelsHigh: Int(h * scale),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
)!
rep.size = NSSize(width: w, height: h)

NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
NSGraphicsContext.current = ctx
let cg = ctx.cgContext

// Light theme background gradient (clean macOS light aesthetic)
let bgRect = CGRect(x: 0, y: 0, width: w, height: h)
let bgGrad = NSGradient(colors: [
    NSColor(calibratedRed: 0.985, green: 0.99, blue: 1.0, alpha: 1.0),
    NSColor(calibratedRed: 0.935, green: 0.955, blue: 0.985, alpha: 1.0),
])!
bgGrad.draw(in: bgRect, angle: -90)

// Subtle top accent bar
let topAccent = CGRect(x: 0, y: h - 4, width: w, height: 4)
NSColor(calibratedRed: 0.14, green: 0.45, blue: 0.94, alpha: 1.0).setFill()
NSBezierPath(rect: topAccent).fill()

// Title at top
let title = "NTFS Drive \(version)" as NSString
let titlePara = NSMutableParagraphStyle()
titlePara.alignment = .center
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 22, weight: .bold),
    .foregroundColor: NSColor(calibratedRed: 0.11, green: 0.15, blue: 0.22, alpha: 1.0),
    .paragraphStyle: titlePara,
]
title.draw(in: CGRect(x: 0, y: h - 56, width: w, height: 32), withAttributes: titleAttrs)

// Soft rounded drop-zone cards (left: app, right: Applications)
let cardW: CGFloat = 160
let cardH: CGFloat = 168
let cardY: CGFloat = 112
for cx in [175.0, 465.0] as [CGFloat] {
    let rect = CGRect(x: cx - cardW / 2, y: cardY, width: cardW, height: cardH)
    let path = NSBezierPath(roundedRect: rect, xRadius: 20, yRadius: 20)
    NSColor.white.withAlphaComponent(0.82).setFill()
    path.fill()
    NSColor(calibratedRed: 0.80, green: 0.85, blue: 0.92, alpha: 1.0).setStroke()
    path.lineWidth = 1.5
    path.stroke()
}

// Sleek blue arrow pointing right between the two cards
let arrowY: CGFloat = cardY + cardH / 2
let arrowPath = NSBezierPath()
arrowPath.move(to: CGPoint(x: 286, y: arrowY))
arrowPath.line(to: CGPoint(x: 348, y: arrowY))
arrowPath.move(to: CGPoint(x: 332, y: arrowY + 14))
arrowPath.line(to: CGPoint(x: 350, y: arrowY))
arrowPath.line(to: CGPoint(x: 332, y: arrowY - 14))
NSColor(calibratedRed: 0.14, green: 0.45, blue: 0.94, alpha: 0.9).setStroke()
arrowPath.lineWidth = 4.5
arrowPath.lineCapStyle = .round
arrowPath.lineJoinStyle = .round
arrowPath.stroke()

// Bottom instruction text
let sub = "NTFSDrive 앱을 Applications 폴더로 드래그하여 설치하세요" as NSString
let subAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 13, weight: .medium),
    .foregroundColor: NSColor(calibratedRed: 0.34, green: 0.40, blue: 0.49, alpha: 1.0),
    .paragraphStyle: titlePara,
]
sub.draw(in: CGRect(x: 0, y: 40, width: w, height: 24), withAttributes: subAttrs)

NSGraphicsContext.restoreGraphicsState()

let data = rep.representation(using: .png, properties: [:])!
try data.write(to: URL(fileURLWithPath: outPath))
SWIFT

swift "$WORK_DIR/gen_bg.swift" "$VERSION" "$WORK_DIR/stage/.background/background.png"

# 2. Populate staging folder
cp -R "$APP_PATH" "$WORK_DIR/stage/NTFSDrive.app"
ln -s /Applications "$WORK_DIR/stage/Applications"
if [ -f "$ROOT_DIR/Resources/AppIcon.icns" ]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$WORK_DIR/stage/.VolumeIcon.icns"
fi

# 3. Create temporary read-write DMG
RW_DMG="$WORK_DIR/temp_rw.dmg"
hdiutil create -srcfolder "$WORK_DIR/stage" \
  -volname "$VOL_NAME" \
  -fs HFS+ \
  -format UDRW \
  -size 40m \
  "$RW_DMG" >/dev/null

MOUNT_DIR="/Volumes/$VOL_NAME"
if [ -d "$MOUNT_DIR" ]; then
  hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
fi

hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" >/dev/null
sleep 1

# Enable custom volume icon if SetFile is available
if command -v SetFile >/dev/null 2>&1 && [ -f "$MOUNT_DIR/.VolumeIcon.icns" ]; then
  SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns" || true
  SetFile -a C "$MOUNT_DIR" || true
fi

# 4. Style Finder window (Light theme background, icon positions, size)
osascript << APPLESCRIPT || true
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {260, 180, 900, 580}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 96
        set text size of viewOptions to 13
        set background picture of viewOptions to file ".background:background.png"
        set position of item "NTFSDrive.app" of container window to {175, 200}
        set position of item "Applications" of container window to {465, 200}
        close
        open
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$MOUNT_DIR" >/dev/null

# 5. Convert to compressed read-only DMG
rm -f "$DMG_OUT"
hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_OUT" >/dev/null
rm -rf "$WORK_DIR"
ls -lh "$DMG_OUT"
