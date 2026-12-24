import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ImageMosaicSaveMode: Sendable {
    case overwrite
    case saveSameDirectory
}

/// Holds full-resolution oriented RGBA pixel buffers and precomputed mosaic block averages
/// for zero-latency interactive painting and lossless-dimension export.
final class MosaicDocument: @unchecked Sendable {
    let sourceURL: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let blockSize: Int
    let gridCols: Int
    let gridRows: Int
    let originalCGImage: CGImage

    private let originalRGBA: [UInt8]
    private let mosaicBlockColors: [UInt8] // 4 bytes (RGBA) per grid cell

    init(url: URL) throws {
        self.sourceURL = url
        let cgImg = try Self.loadOrientedCGImage(from: url)
        let w = cgImg.width
        let h = cgImg.height
        guard w > 0, h > 0 else {
            throw ToolError.invalidInput("无效的图片尺寸: \(url.lastPathComponent)")
        }

        self.pixelWidth = w
        self.pixelHeight = h

        // Adaptive block size so text/faces are reliably obscured at any image resolution
        let adaptiveBlock = max(10, min(96, Int((Double(max(w, h)) / 64.0).rounded())))
        self.blockSize = adaptiveBlock
        self.gridCols = (w + adaptiveBlock - 1) / adaptiveBlock
        self.gridRows = (h + adaptiveBlock - 1) / adaptiveBlock

        // Extract canonical premultipliedLast 8-bit sRGB RGBA buffer
        let bytesPerRow = w * 4
        var raw = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = raw.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: w,
                      height: h,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }

        guard ok else {
            throw ToolError.executionFailed("无法解码图片像素缓冲区")
        }

        self.originalRGBA = raw
        self.originalCGImage = Self.makeCGImage(from: raw, width: w, height: h) ?? cgImg
        self.mosaicBlockColors = Self.precomputeBlockColors(
            rgba: raw,
            width: w,
            height: h,
            blockSize: adaptiveBlock,
            cols: (w + adaptiveBlock - 1) / adaptiveBlock,
            rows: (h + adaptiveBlock - 1) / adaptiveBlock
        )
    }

    func renderCompositeCGImage(maskGrid: [Bool]) -> CGImage {
        guard maskGrid.count == gridCols * gridRows,
              maskGrid.contains(true) else {
            return originalCGImage
        }

        var out = originalRGBA
        let w = pixelWidth
        let h = pixelHeight
        let bSize = blockSize
        let cols = gridCols

        out.withUnsafeMutableBufferPointer { outBuf in
            mosaicBlockColors.withUnsafeBufferPointer { colorBuf in
                guard let outBase = outBuf.baseAddress,
                      let colBase = colorBuf.baseAddress else { return }

                for row in 0..<gridRows {
                    let rowOffset = row * cols
                    let yStart = row * bSize
                    let yEnd = min(h, yStart + bSize)

                    for col in 0..<cols {
                        let cellIdx = rowOffset + col
                        guard maskGrid[cellIdx] else { continue }

                        let cIdx = cellIdx * 4
                        let r = colBase[cIdx]
                        let g = colBase[cIdx + 1]
                        let b = colBase[cIdx + 2]
                        let a = colBase[cIdx + 3]

                        let xStart = col * bSize
                        let xEnd = min(w, xStart + bSize)

                        for py in yStart..<yEnd {
                            var pxOffset = (py * w + xStart) * 4
                            for _ in xStart..<xEnd {
                                outBase[pxOffset] = r
                                outBase[pxOffset + 1] = g
                                outBase[pxOffset + 2] = b
                                outBase[pxOffset + 3] = a
                                pxOffset += 4
                            }
                        }
                    }
                }
            }
        }

        return Self.makeCGImage(from: out, width: w, height: h) ?? originalCGImage
    }

    /// Marks mosaic cells intersecting the capsule segment from `p0` to `p1` (in image pixel coordinates, top-left origin).
    @discardableResult
    func paintSegment(
        from p0: CGPoint,
        to p1: CGPoint,
        radiusPx: CGFloat,
        into maskGrid: inout [Bool]
    ) -> Bool {
        guard maskGrid.count == gridCols * gridRows else { return false }

        let bSize = CGFloat(blockSize)
        let r = max(bSize * 0.45, radiusPx)
        let minX = max(0, min(p0.x, p1.x) - r)
        let maxX = min(CGFloat(pixelWidth), max(p0.x, p1.x) + r)
        let minY = max(0, min(p0.y, p1.y) - r)
        let maxY = min(CGFloat(pixelHeight), max(p0.y, p1.y) + r)

        if minX >= maxX || minY >= maxY { return false }

        let colStart = max(0, Int(floor(minX / bSize)))
        let colEnd = min(gridCols - 1, Int(floor(maxX / bSize)))
        let rowStart = max(0, Int(floor(minY / bSize)))
        let rowEnd = min(gridRows - 1, Int(floor(maxY / bSize)))
        if colStart > colEnd || rowStart > rowEnd { return false }

        let rSq = (r + bSize * 0.35) * (r + bSize * 0.35)
        var changed = false

        for row in rowStart...rowEnd {
            let cy = min(CGFloat(pixelHeight), (CGFloat(row) + 0.5) * bSize)
            for col in colStart...colEnd {
                let idx = row * gridCols + col
                if maskGrid[idx] { continue }
                let cx = min(CGFloat(pixelWidth), (CGFloat(col) + 0.5) * bSize)
                let distSq = Self.distanceSquaredToSegment(point: CGPoint(x: cx, y: cy), a: p0, b: p1)
                if distSq <= rSq {
                    maskGrid[idx] = true
                    changed = true
                }
            }
        }
        return changed
    }

    func paintRect(_ pixelRect: CGRect, into maskGrid: inout [Bool]) {
        guard maskGrid.count == gridCols * gridRows else { return }
        let clamped = pixelRect.intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard !clamped.isNull, !clamped.isEmpty else { return }

        let bSize = CGFloat(blockSize)
        let colStart = max(0, Int(floor(clamped.minX / bSize)))
        let colEnd = min(gridCols - 1, Int(floor((clamped.maxX - 0.001) / bSize)))
        let rowStart = max(0, Int(floor(clamped.minY / bSize)))
        let rowEnd = min(gridRows - 1, Int(floor((clamped.maxY - 0.001) / bSize)))
        guard colStart <= colEnd, rowStart <= rowEnd else { return }

        for r in rowStart...rowEnd {
            for c in colStart...colEnd {
                maskGrid[r * gridCols + c] = true
            }
        }
    }

    // MARK: - Helpers

    private static func loadOrientedCGImage(from url: URL) throws -> CGImage {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ToolError.executionFailed("无法读取图片: \(url.lastPathComponent)")
        }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxSide = max(rawW, rawH)

        if maxSide > 0 {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide
            ]
            if let oriented = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
                return oriented
            }
        }

        if let direct = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return direct
        }
        throw ToolError.executionFailed("无法解码图片内容: \(url.lastPathComponent)")
    }

    private static func precomputeBlockColors(
        rgba: [UInt8],
        width: Int,
        height: Int,
        blockSize: Int,
        cols: Int,
        rows: Int
    ) -> [UInt8] {
        var colors = [UInt8](repeating: 0, count: cols * rows * 4)
        rgba.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for row in 0..<rows {
                let y0 = row * blockSize
                let y1 = min(height, y0 + blockSize)
                for col in 0..<cols {
                    let x0 = col * blockSize
                    let x1 = min(width, x0 + blockSize)

                    var sumR = 0, sumG = 0, sumB = 0, sumA = 0
                    var count = 0
                    for py in y0..<y1 {
                        var off = (py * width + x0) * 4
                        for _ in x0..<x1 {
                            sumR += Int(base[off])
                            sumG += Int(base[off + 1])
                            sumB += Int(base[off + 2])
                            sumA += Int(base[off + 3])
                            count += 1
                            off += 4
                        }
                    }

                    let cellOut = (row * cols + col) * 4
                    if count > 0 {
                        colors[cellOut] = UInt8(sumR / count)
                        colors[cellOut + 1] = UInt8(sumG / count)
                        colors[cellOut + 2] = UInt8(sumB / count)
                        colors[cellOut + 3] = UInt8(sumA / count)
                    }
                }
            }
        }
        return colors
    }

    private static func makeCGImage(from rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let data = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func distanceSquaredToSegment(point p: CGPoint, a: CGPoint, b: CGPoint) -> CGFloat {
        let abx = b.x - a.x
        let aby = b.y - a.y
        let lenSq = abx * abx + aby * aby
        if lenSq <= 0.0001 {
            let dx = p.x - a.x
            let dy = p.y - a.y
            return dx * dx + dy * dy
        }
        let t = max(0, min(1, ((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq))
        let projX = a.x + t * abx
        let projY = a.y + t * aby
        let dx = p.x - projX
        let dy = p.y - projY
        return dx * dx + dy * dy
    }
}

enum ImageMosaicEngine {
    static func save(
        document: MosaicDocument,
        maskGrid: [Bool],
        mode: ImageMosaicSaveMode,
        cancellation: CancellationToken
    ) async throws -> URL {
        if cancellation.isCancelled { throw ToolError.cancelled }

        let rendered = document.renderCompositeCGImage(maskGrid: maskGrid)
        let input = document.sourceURL
        let parentDir = input.deletingLastPathComponent()
        let rawExt = input.pathExtension.isEmpty ? "png" : input.pathExtension
        let lowerExt = rawExt.lowercased()

        let tempURL = parentDir.appendingPathComponent(".t4e_mos_\(UUID().uuidString.prefix(8)).\(lowerExt)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        try await encode(cgImage: rendered, to: tempURL, lowerExt: lowerExt, cancellation: cancellation)

        guard FileManager.default.fileExists(atPath: tempURL.path),
              FileNaming.fileSize(tempURL) > 0 else {
            throw ToolError.executionFailed("保存马赛克图片失败")
        }

        switch mode {
        case .overwrite:
            try FileNaming.atomicReplace(original: input, with: tempURL)
            return input
        case .saveSameDirectory:
            let baseName = input.deletingPathExtension().lastPathComponent + "_mosaic"
            let dest = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: rawExt)
            try FileManager.default.moveItem(at: tempURL, to: dest)
            return dest
        }
    }

    private static func encode(
        cgImage: CGImage,
        to destination: URL,
        lowerExt: String,
        cancellation: CancellationToken
    ) async throws {
        switch lowerExt {
        case "webp":
            let pngTmp = destination.deletingLastPathComponent()
                .appendingPathComponent(".t4e_webp_src_\(UUID().uuidString.prefix(6)).png")
            defer { try? FileManager.default.removeItem(at: pngTmp) }
            try writeCGImage(cgImage, to: pngTmp, utType: .png, quality: nil)
            let cwebp = try ToolPaths.require("cwebp")
            let res = try await ProcessRunner.run(
                executable: cwebp,
                arguments: ["-q", "90", "-m", "4", "-mt", pngTmp.path, "-o", destination.path],
                cancellation: cancellation
            )
            guard res.exitCode == 0 else {
                throw ToolError.executionFailed("WebP 保存失败")
            }

        case "jpg", "jpeg":
            try writeCGImage(cgImage, to: destination, utType: .jpeg, quality: 0.92)

        case "heic", "heif":
            try writeCGImage(cgImage, to: destination, utType: .heic, quality: 0.90)

        case "tif", "tiff":
            try writeCGImage(cgImage, to: destination, utType: .tiff, quality: nil)

        case "bmp":
            try writeCGImage(cgImage, to: destination, utType: .bmp, quality: nil)

        default:
            try writeCGImage(cgImage, to: destination, utType: .png, quality: nil)
        }
    }

    private static func writeCGImage(
        _ cgImage: CGImage,
        to url: URL,
        utType: UTType,
        quality: Double?
    ) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType.identifier as CFString, 1, nil) else {
            throw ToolError.executionFailed("不支持的目标图片格式: \(utType.identifier)")
        }
        var opts: [CFString: Any] = [:]
        if let quality {
            opts[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ToolError.executionFailed("图片编码写入失败")
        }
    }
}
