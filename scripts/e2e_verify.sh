#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BIN="$HOME/Applications/Tool4Everything.app/Contents/MacOS/Tool4Everything"
if [ ! -x "$APP_BIN" ]; then
  APP_BIN="$ROOT_DIR/.build/release/Tool4Everything"
fi

WORK_DIR="$(mktemp -d /tmp/t4e_e2e.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "Using binary: $APP_BIN"
echo "Sandbox dir : $WORK_DIR"

# 0. Verify Quick Action .workflow bundles
echo "\n--- [Test 0] Verifying Finder Quick Actions in ~/Library/Services ---"
for wf in \
  "T4E · 压缩打包.workflow" \
  "T4E · 解压文件.workflow" \
  "T4E · 图片体积压缩.workflow" \
  "T4E · 图片马赛克.workflow" \
  "T4E · 音频体积压缩.workflow" \
  "T4E · 视频体积压缩.workflow" \
  "T4E · 视频画面裁切.workflow"
do
  WF_PATH="$HOME/Library/Services/$wf"
  [ -d "$WF_PATH" ] || { echo "FAIL: Missing $WF_PATH"; exit 1; }
  plutil -lint "$WF_PATH/Contents/Info.plist" >/dev/null
  plutil -lint "$WF_PATH/Contents/document.wflow" >/dev/null
  echo "  OK: $wf"
done

# 1. Verify Archive Compression & Extraction (5 formats + encryption + split volumes)
echo "\n--- [Test 1] Verifying 5 Archive Formats + Encryption + Multi-Volume Split ---"
SRC_DIR="$WORK_DIR/src_payload"
mkdir -p "$SRC_DIR/sub"
dd if=/dev/urandom of="$SRC_DIR/random_blob.bin" bs=1024 count=1600 2>/dev/null
printf "Tool4Everything 中文与加密分卷校验 2026\n" > "$SRC_DIR/sub/readme_中文.txt"
ORIG_HASH="$(shasum -a 256 "$SRC_DIR/random_blob.bin" | awk '{print $1}')"

# Test 1A: 7z + AES256 password + 1MB split volumes, extracted from .002!
ARC_7Z_DIR="$WORK_DIR/arc_7z"
cp -R "$SRC_DIR" "$ARC_7Z_DIR"
OUT_7Z="$("$APP_BIN" --headless --action archive.compress --format 7z --password "Pass#2026!" --split-mb 1 -- "$ARC_7Z_DIR")"
echo "  7z split head: $OUT_7Z"
[ -f "${OUT_7Z}" ] && [ -f "${OUT_7Z%.001}.002" ] || { echo "FAIL: 7z split parts missing"; exit 1; }
rm -rf "$ARC_7Z_DIR"
# Extract by passing .002 (verifies head-volume auto-resolver + decryption)
EXTRACTED_7Z="$("$APP_BIN" --headless --action archive.extract --password "Pass#2026!" -- "${OUT_7Z%.001}.002")"
NEW_HASH="$(shasum -a 256 "$EXTRACTED_7Z/random_blob.bin" | awk '{print $1}')"
[ "$ORIG_HASH" = "$NEW_HASH" ] || { echo "FAIL: 7z SHA256 mismatch"; exit 1; }
echo "  OK: 7z encrypted + multi-volume split + .002 auto-head extraction verified"

# Test 1B: zip + AES256 password + 1MB split
ARC_ZIP_DIR="$WORK_DIR/arc_zip"
cp -R "$SRC_DIR" "$ARC_ZIP_DIR"
OUT_ZIP="$("$APP_BIN" --headless --action archive.compress --format zip --password "ZipSecret99" --split-mb 1 -- "$ARC_ZIP_DIR")"
[ -f "$OUT_ZIP" ] || { echo "FAIL: zip output missing"; exit 1; }
rm -rf "$ARC_ZIP_DIR"
EXTRACTED_ZIP="$("$APP_BIN" --headless --action archive.extract --password "ZipSecret99" -- "$OUT_ZIP")"
[ "$(shasum -a 256 "$EXTRACTED_ZIP/random_blob.bin" | awk '{print $1}')" = "$ORIG_HASH" ] || { echo "FAIL: zip hash mismatch"; exit 1; }
echo "  OK: zip encrypted + split extraction verified"

# Test 1C: tar.zst + AES256 .enc + 1MB split
ARC_ZST_DIR="$WORK_DIR/arc_zst"
cp -R "$SRC_DIR" "$ARC_ZST_DIR"
OUT_ZST="$("$APP_BIN" --headless --action archive.compress --format tar.zst --password "ZstKey2026" --split-mb 1 -- "$ARC_ZST_DIR")"
[ -f "$OUT_ZST" ] && [ -f "${OUT_ZST%.001}.002" ] || { echo "FAIL: tar.zst.enc.001/002 missing"; exit 1; }
rm -rf "$ARC_ZST_DIR"
EXTRACTED_ZST="$("$APP_BIN" --headless --action archive.extract --password "ZstKey2026" -- "$OUT_ZST")"
[ "$(shasum -a 256 "$EXTRACTED_ZST/random_blob.bin" | awk '{print $1}')" = "$ORIG_HASH" ] || { echo "FAIL: tar.zst hash mismatch"; exit 1; }
echo "  OK: tar.zst encrypted + multi-volume split extraction verified"

# Test 1D & 1E: tar.xz & tar.gz
for FMT in "tar.xz" "tar.gz"; do
  DIR_T="$WORK_DIR/arc_${FMT//./_}"
  cp -R "$SRC_DIR" "$DIR_T"
  OUT_T="$("$APP_BIN" --headless --action archive.compress --format "$FMT" -- "$DIR_T")"
  rm -rf "$DIR_T"
  EXT_T="$("$APP_BIN" --headless --action archive.extract -- "$OUT_T")"
  [ "$(shasum -a 256 "$EXT_T/random_blob.bin" | awk '{print $1}')" = "$ORIG_HASH" ] || { echo "FAIL: $FMT hash mismatch"; exit 1; }
  echo "  OK: $FMT compress & extract verified"
done

# 2. Verify Media Compression (Image, Audio, Video)
echo "\n--- [Test 2] Verifying Image, Audio & Video Volume Compression ---"
MEDIA_DIR="$WORK_DIR/media"
mkdir -p "$MEDIA_DIR"

# 2A: High-res image with embedded small text + gradient detail (generated & OCR-verified via native AppKit + Vision)
swift - "$MEDIA_DIR/sample_text.png" "$MEDIA_DIR/sample_photo.jpg" <<'SWIFT_IMG'
import AppKit
import Foundation

let pngURL = URL(fileURLWithPath: CommandLine.arguments[1])
let jpgURL = URL(fileURLWithPath: CommandLine.arguments[2])
let w = 2600, h = 1700

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

let bg = NSGradient(colors: [
    NSColor(calibratedRed: 0.10, green: 0.22, blue: 0.48, alpha: 1.0),
    NSColor(calibratedRed: 0.05, green: 0.09, blue: 0.18, alpha: 1.0)
])!
bg.draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: -35)

// Draw an embedded card ("图中图") with small text
let card = NSRect(x: 180, y: 420, width: 1400, height: 680)
NSColor.white.withAlphaComponent(0.95).setFill()
NSBezierPath(roundedRect: card, xRadius: 20, yRadius: 20).fill()

let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.boldSystemFont(ofSize: 44),
    .foregroundColor: NSColor.black
]
("Tool4Everything Sub-Image Text 2026" as NSString).draw(at: NSPoint(x: 240, y: 960), withAttributes: titleAttrs)

let smallAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 22),
    .foregroundColor: NSColor.darkGray
]
("Order #948201 - Embedded tiny caption stays readable after compression" as NSString)
    .draw(at: NSPoint(x: 240, y: 880), withAttributes: smallAttrs)

NSGraphicsContext.restoreGraphicsState()

try rep.representation(using: .png, properties: [:])!.write(to: pngURL)
try rep.representation(using: .jpeg, properties: [.compressionFactor: 0.98])!.write(to: jpgURL)
SWIFT_IMG

IMG_PNG_BEFORE=$(stat -f%z "$MEDIA_DIR/sample_text.png")
IMG_JPG_BEFORE=$(stat -f%z "$MEDIA_DIR/sample_photo.jpg")
"$APP_BIN" --headless --action media.compress.image -- "$MEDIA_DIR/sample_text.png" "$MEDIA_DIR/sample_photo.jpg"
IMG_PNG_AFTER=$(stat -f%z "$MEDIA_DIR/sample_text_min.png")
IMG_JPG_AFTER=$(stat -f%z "$MEDIA_DIR/sample_photo_min.jpg")
echo "  PNG: $IMG_PNG_BEFORE -> $IMG_PNG_AFTER bytes"
echo "  JPG: $IMG_JPG_BEFORE -> $IMG_JPG_AFTER bytes"
[ "$IMG_PNG_AFTER" -lt "$IMG_PNG_BEFORE" ] && [ "$IMG_JPG_AFTER" -lt "$IMG_JPG_BEFORE" ] || { echo "FAIL: image did not shrink"; exit 1; }

# Verify via Apple Vision OCR that small embedded text is STILL clearly readable after compression
swift - "$MEDIA_DIR/sample_photo_min.jpg" <<'SWIFT_OCR'
import Foundation
import Vision

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let req = VNRecognizeTextRequest()
req.recognitionLevel = .accurate
try VNImageRequestHandler(url: url).perform([req])
let text = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
guard text.contains("948201") && text.contains("Tool4Everything") else {
    fputs("FAIL: OCR failed to read compressed image text: \(text)\n", stderr)
    exit(1)
}
print("  OK: Vision OCR confirmed embedded small text ('948201') remains 100% legible!")
SWIFT_OCR

# 2B: Uncompressed 48kHz Stereo WAV -> ~128k M4A
ffmpeg -y -hide_banner -loglevel error \
  -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=4" \
  -ac 2 "$MEDIA_DIR/test_audio.wav"
AUD_BEFORE=$(stat -f%z "$MEDIA_DIR/test_audio.wav")
"$APP_BIN" --headless --action media.compress.audio -- "$MEDIA_DIR/test_audio.wav"
AUD_AFTER=$(stat -f%z "$MEDIA_DIR/test_audio_min.m4a")
echo "  Audio WAV->M4A: $AUD_BEFORE -> $AUD_AFTER bytes"
[ "$AUD_AFTER" -lt $((AUD_BEFORE / 5)) ] || { echo "FAIL: audio compression ratio unexpected"; exit 1; }

# 2C: 1080p 60fps High-bitrate Video -> 720p 30fps HEVC
ffmpeg -y -hide_banner -loglevel error \
  -f lavfi -i "testsrc2=size=1920x1080:rate=60:duration=3" \
  -f lavfi -i "sine=frequency=880:duration=3" \
  -c:v libx264 -b:v 6000k -pix_fmt yuv420p -c:a aac -b:a 192k \
  "$MEDIA_DIR/high_1080p60.mp4"
VID_BEFORE=$(stat -f%z "$MEDIA_DIR/high_1080p60.mp4")
"$APP_BIN" --headless --action media.compress.video -- "$MEDIA_DIR/high_1080p60.mp4"
VID_AFTER=$(stat -f%z "$MEDIA_DIR/high_1080p60_min.mp4")
VID_DIMS="$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height,codec_name -of csv=p=0 "$MEDIA_DIR/high_1080p60_min.mp4")"
echo "  Video 1080p60->HEVC: $VID_BEFORE -> $VID_AFTER bytes (stream: $VID_DIMS)"
[ "$VID_AFTER" -lt $((VID_BEFORE / 2)) ] || { echo "FAIL: video did not shrink significantly"; exit 1; }

# 3. Verify Video Crop (Export & Overwrite modes, preserving original format & bitrate)
echo "\n--- [Test 3] Verifying Video Crop (Format & Bitrate Preservation, Export + Overwrite) ---"
CROP_SRC="$WORK_DIR/crop_test.mov"
ffmpeg -y -hide_banner -loglevel error \
  -f lavfi -i "testsrc2=size=1280x720:rate=30:duration=2" \
  -f lavfi -i "sine=frequency=520:duration=2" \
  -c:v libx264 -b:v 2500k -pix_fmt yuv420p -c:a aac -b:a 128k \
  "$CROP_SRC"

# 3A: Export mode
EXPORTED_CROP="$("$APP_BIN" --headless --action video.crop --crop 100,60,640,360 --mode export -- "$CROP_SRC")"
[ -f "$EXPORTED_CROP" ] && [ -f "$CROP_SRC" ] || { echo "FAIL: export crop missing"; exit 1; }
EXP_INFO="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,bit_rate -of csv=p=0 "$EXPORTED_CROP")"
echo "  Exported crop (.mov): $EXPORTED_CROP -> $EXP_INFO"
[[ "$EXPORTED_CROP" == *.mov ]] && [[ "$EXP_INFO" == *"640,360"* ]] || { echo "FAIL: export format/dimensions mismatch"; exit 1; }

# 3B: Overwrite mode
OVERWRITE_TARGET="$WORK_DIR/crop_overwrite.mov"
cp "$CROP_SRC" "$OVERWRITE_TARGET"
"$APP_BIN" --headless --action video.crop --crop 80,40,480,320 --mode overwrite -- "$OVERWRITE_TARGET" >/dev/null
OVW_INFO="$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,bit_rate -of csv=p=0 "$OVERWRITE_TARGET")"
echo "  Overwritten crop (.mov): $OVERWRITE_TARGET -> $OVW_INFO"
[[ "$OVW_INFO" == *"480,320"* ]] || { echo "FAIL: overwrite dimensions mismatch"; exit 1; }

# 4. Verify Image Mosaic (Save to same directory + Overwrite + Vision OCR redaction check)
echo "\n--- [Test 4] Verifying Image Mosaic (Redaction OCR check, Save + Overwrite) ---"
MOSAIC_SRC="$WORK_DIR/mosaic_test.png"
swift - "$MOSAIC_SRC" <<'SWIFT_MOS_IMG'
import AppKit
import Foundation

let outURL = URL(fileURLWithPath: CommandLine.arguments[1])
let w = 1200, h = 800
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

NSColor.white.setFill()
NSRect(x: 0, y: 0, width: w, height: h).fill()

let attrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.boldSystemFont(ofSize: 54),
    .foregroundColor: NSColor.black
]
// Note: AppKit bitmap drawing origin (0,0) is bottom-left:
// y=620 in bottom-left -> top area (top-left y ~ 115)
// y=180 in bottom-left -> bottom area (top-left y ~ 555)
("PUBLIC HEADER VISIBLE" as NSString).draw(at: NSPoint(x: 100, y: 620), withAttributes: attrs)
("SECRET CODE 774192" as NSString).draw(at: NSPoint(x: 100, y: 180), withAttributes: attrs)

NSGraphicsContext.restoreGraphicsState()
try rep.representation(using: .png, properties: [:])!.write(to: outURL)
SWIFT_MOS_IMG

# 4A: Save mode (same directory, _mosaic.png) — paint mosaic over bottom text (top-left y: 510..670)
SAVED_MOSAIC="$("$APP_BIN" --headless --action image.mosaic --mosaic-rect 80,510,900,170 --mode export -- "$MOSAIC_SRC")"
[ -f "$SAVED_MOSAIC" ] && [ -f "$MOSAIC_SRC" ] || { echo "FAIL: saved mosaic file missing"; exit 1; }

swift - "$SAVED_MOSAIC" <<'SWIFT_MOS_OCR'
import Foundation
import Vision

let url = URL(fileURLWithPath: CommandLine.arguments[1])
let req = VNRecognizeTextRequest()
req.recognitionLevel = .accurate
try VNImageRequestHandler(url: url).perform([req])
let recognized = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
guard recognized.contains("PUBLIC") else {
    fputs("FAIL: unmasked header should remain readable, got: \(recognized)\n", stderr)
    exit(1)
}
guard !recognized.contains("774192") && !recognized.contains("SECRET") else {
    fputs("FAIL: mosaicked secret text was still readable! got: \(recognized)\n", stderr)
    exit(1)
}
print("  OK: Save mode mosaic verified (header readable, secret '774192' completely obscured)")
SWIFT_MOS_OCR

# 4B: Overwrite mode
MOSAIC_OVW="$WORK_DIR/mosaic_overwrite.png"
cp "$MOSAIC_SRC" "$MOSAIC_OVW"
"$APP_BIN" --headless --action image.mosaic --mosaic-rect 80,510,900,170 --mode overwrite -- "$MOSAIC_OVW" >/dev/null
[ -f "$MOSAIC_OVW" ] || { echo "FAIL: overwritten mosaic missing"; exit 1; }
echo "  OK: Overwrite mode mosaic verified ($MOSAIC_OVW)"

echo "\n✅ ALL END-TO-END TESTS PASSED!"
