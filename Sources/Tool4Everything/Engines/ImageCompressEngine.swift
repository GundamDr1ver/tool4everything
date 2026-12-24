import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Vision

struct ImageAnalysisProfile {
    let width: Int
    let height: Int
    let hasAlpha: Bool
    let textObservationCount: Int
    let smallestTextPixelHeight: Double?
    let faceCount: Int
    let smallestFacePixelHeight: Double?

    var maxLongEdgeTarget: Int {
        let currentMax = max(width, height)
        guard currentMax > 0 else { return 1280 }

        // 1. Protect embedded text legibility ("图中图的文字") -> ensure smallest text stays >= 14px high
        if textObservationCount > 0, let minText = smallestTextPixelHeight, minText > 4 {
            let requiredScale = 14.5 / minText
            if requiredScale >= 0.95 {
                return min(currentMax, 2560)
            }
            let neededEdge = Int((Double(currentMax) * requiredScale).rounded(.up))
            return min(currentMax, max(1440, min(2560, neededEdge)))
        }

        // 2. Protect human face recognition -> ensure smallest face stays >= 56px high
        if faceCount > 0, let minFace = smallestFacePixelHeight, minFace > 12 {
            let requiredScale = 56.0 / minFace
            if requiredScale >= 0.95 {
                return min(currentMax, 2048)
            }
            let neededEdge = Int((Double(currentMax) * requiredScale).rounded(.up))
            return min(currentMax, max(1280, min(2048, neededEdge)))
        }

        // 3. General content / scene recognition
        return min(currentMax, 1280)
    }

    var lossyQuality: Int {
        if textObservationCount >= 3 {
            return 56
        } else if textObservationCount > 0 || faceCount > 0 {
            return 46
        } else {
            return 40
        }
    }

    var pngquantQualityRange: String {
        if textObservationCount > 0 {
            return "42-72"
        } else if faceCount > 0 {
            return "36-66"
        } else {
            return "30-58"
        }
    }
}

enum ImageCompressEngine {
    static func compressBatch(
        inputs: [URL],
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard !inputs.isEmpty else {
            throw ToolError.invalidInput("未选择图片文件")
        }

        var totalBefore: Int64 = 0
        var totalAfter: Int64 = 0
        let total = inputs.count

        for (index, input) in inputs.enumerated() {
            if cancellation.isCancelled { throw ToolError.cancelled }
            let baseProgress = Double(index) / Double(total)
            onProgress(baseProgress + 0.02, "正在分析并压缩 (\(index + 1)/\(total)) \(input.lastPathComponent)…")

            let before = FileNaming.fileSize(input)
            let outURL = try await compressSingle(input: input, cancellation: cancellation)
            let after = FileNaming.fileSize(outURL)

            totalBefore += before
            totalAfter += after
            onProgress(Double(index + 1) / Double(total), "已完成 \(index + 1)/\(total)")
        }

        return "图片压缩完成 (\(total)张): \(FileNaming.compressionSummary(before: totalBefore, after: totalAfter))"
    }

    static func compressSingle(input: URL, cancellation: CancellationToken) async throws -> URL {
        let profile = analyzeImage(at: input)
        let parentDir = input.deletingLastPathComponent()
        let baseName = input.deletingPathExtension().lastPathComponent + "_min"
        let lowerExt = input.pathExtension.lowercased()
        let beforeSize = FileNaming.fileSize(input)

        let outExt: String
        switch lowerExt {
        case "png":
            outExt = "png"
        case "webp":
            outExt = "webp"
        case "heic", "heif":
            outExt = lowerExt
        case "jpg", "jpeg":
            outExt = lowerExt
        default:
            outExt = profile.hasAlpha ? "png" : "jpg"
        }

        let targetURL = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: outExt)
        let tempURL = parentDir.appendingPathComponent(".t4e_img_\(UUID().uuidString.prefix(8)).\(outExt)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let targetEdge = profile.maxLongEdgeTarget
        let needsResize = max(profile.width, profile.height) > targetEdge

        switch outExt {
        case "png":
            try await compressPNG(
                input: input,
                tempOut: tempURL,
                targetEdge: needsResize ? targetEdge : nil,
                qualityRange: profile.pngquantQualityRange,
                cancellation: cancellation
            )
        case "webp":
            try await compressWebP(
                input: input,
                tempOut: tempURL,
                profile: profile,
                targetEdge: needsResize ? targetEdge : nil,
                cancellation: cancellation
            )
        case "heic", "heif":
            let ok = compressHEICNative(
                input: input,
                tempOut: tempURL,
                maxEdge: targetEdge,
                quality: Double(profile.lossyQuality) / 100.0
            )
            if !ok {
                try await compressJPEGWithMagick(
                    input: input,
                    tempOut: tempURL,
                    targetEdge: targetEdge,
                    quality: profile.lossyQuality,
                    cancellation: cancellation
                )
            }
        default:
            try await compressJPEGWithMagick(
                input: input,
                tempOut: tempURL,
                targetEdge: targetEdge,
                quality: profile.lossyQuality,
                cancellation: cancellation
            )
        }

        let afterSize = FileNaming.fileSize(tempURL)
        if afterSize <= 0 {
            throw ToolError.executionFailed("图片压缩未生成有效输出: \(input.lastPathComponent)")
        }

        if beforeSize > 0 && afterSize >= beforeSize {
            try? FileManager.default.removeItem(at: tempURL)
            try FileManager.default.copyItem(at: input, to: targetURL)
            return targetURL
        }

        try FileManager.default.moveItem(at: tempURL, to: targetURL)
        return targetURL
    }

    // MARK: - Vision Content Analysis

    private static func analyzeImage(at url: URL) -> ImageAnalysisProfile {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return ImageAnalysisProfile(
                width: 0, height: 0, hasAlpha: false,
                textObservationCount: 0, smallestTextPixelHeight: nil,
                faceCount: 0, smallestFacePixelHeight: nil
            )
        }

        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let hasAlpha = (props[kCGImagePropertyHasAlpha] as? Bool) ?? false

        guard w > 0, h > 0 else {
            return ImageAnalysisProfile(
                width: w, height: h, hasAlpha: hasAlpha,
                textObservationCount: 0, smallestTextPixelHeight: nil,
                faceCount: 0, smallestFacePixelHeight: nil
            )
        }

        let textReq = VNRecognizeTextRequest()
        textReq.recognitionLevel = .fast
        textReq.usesLanguageCorrection = false

        let faceReq = VNDetectFaceRectanglesRequest()

        let handler = VNImageRequestHandler(url: url, options: [:])
        try? handler.perform([textReq, faceReq])

        let textResults = textReq.results ?? []
        var textHeightsPx: [Double] = []
        for obs in textResults {
            let pxH = Double(obs.boundingBox.height) * Double(h)
            if pxH >= 5.0 {
                textHeightsPx.append(pxH)
            }
        }
        textHeightsPx.sort()
        // Use 15th percentile to resist single-pixel OCR noise while protecting small sub-image text
        let representativeMinText: Double? = textHeightsPx.isEmpty
            ? nil
            : textHeightsPx[max(0, Int(Double(textHeightsPx.count - 1) * 0.15))]

        let faceResults = faceReq.results ?? []
        let faceHeightsPx = faceResults
            .map { Double($0.boundingBox.height) * Double(h) }
            .filter { $0 >= 12.0 }
            .sorted()

        return ImageAnalysisProfile(
            width: w,
            height: h,
            hasAlpha: hasAlpha,
            textObservationCount: textHeightsPx.count,
            smallestTextPixelHeight: representativeMinText,
            faceCount: faceHeightsPx.count,
            smallestFacePixelHeight: faceHeightsPx.first
        )
    }

    // MARK: - Format Encoders

    private static func compressPNG(
        input: URL,
        tempOut: URL,
        targetEdge: Int?,
        qualityRange: String,
        cancellation: CancellationToken
    ) async throws {
        var workingInput = input
        var resizedTemp: URL?
        defer {
            if let resizedTemp {
                try? FileManager.default.removeItem(at: resizedTemp)
            }
        }

        if let targetEdge, let magick = ToolPaths.find("magick") {
            let rTmp = tempOut.deletingLastPathComponent().appendingPathComponent(".t4e_rsz_\(UUID().uuidString.prefix(6)).png")
            let res = try await ProcessRunner.run(
                executable: magick,
                arguments: [input.path, "-auto-orient", "-strip", "-resize", "\(targetEdge)x\(targetEdge)>", rTmp.path],
                cancellation: cancellation
            )
            if res.exitCode == 0 && FileManager.default.fileExists(atPath: rTmp.path) {
                workingInput = rTmp
                resizedTemp = rTmp
            }
        }

        if let pngquant = ToolPaths.find("pngquant") {
            let res = try await ProcessRunner.run(
                executable: pngquant,
                arguments: ["--quality=\(qualityRange)", "--speed", "1", "--strip", "--force", "--output", tempOut.path, "--", workingInput.path],
                cancellation: cancellation
            )
            // pngquant returns 99 when quality falls below min threshold; retry with wider floor
            if res.exitCode != 0 {
                let retry = try await ProcessRunner.run(
                    executable: pngquant,
                    arguments: ["--quality=15-65", "--speed", "1", "--strip", "--force", "--output", tempOut.path, "--", workingInput.path],
                    cancellation: cancellation
                )
                if retry.exitCode != 0, workingInput != input {
                    try FileManager.default.copyItem(at: workingInput, to: tempOut)
                } else if retry.exitCode != 0 {
                    throw ToolError.executionFailed("PNG 压缩失败")
                }
            }
        } else {
            let magick = try ToolPaths.require("magick")
            let edge = targetEdge ?? 1600
            let res = try await ProcessRunner.run(
                executable: magick,
                arguments: [input.path, "-auto-orient", "-strip", "-resize", "\(edge)x\(edge)>", "-colors", "128", tempOut.path],
                cancellation: cancellation
            )
            guard res.exitCode == 0 else {
                throw ToolError.executionFailed("PNG 压缩失败")
            }
        }
    }

    private static func compressWebP(
        input: URL,
        tempOut: URL,
        profile: ImageAnalysisProfile,
        targetEdge: Int?,
        cancellation: CancellationToken
    ) async throws {
        let cwebp = try ToolPaths.require("cwebp")
        var args = ["-q", "\(profile.lossyQuality)", "-m", "6", "-af", "-mt"]
        if let targetEdge, profile.width > 0, profile.height > 0 {
            if profile.width >= profile.height {
                args += ["-resize", "\(targetEdge)", "0"]
            } else {
                args += ["-resize", "0", "\(targetEdge)"]
            }
        }
        args += [input.path, "-o", tempOut.path]
        let res = try await ProcessRunner.run(executable: cwebp, arguments: args, cancellation: cancellation)
        guard res.exitCode == 0 else {
            throw ToolError.executionFailed("WebP 压缩失败")
        }
    }

    private static func compressHEICNative(
        input: URL,
        tempOut: URL,
        maxEdge: Int,
        quality: Double
    ) -> Bool {
        guard let src = CGImageSourceCreateWithURL(input as CFURL, nil) else { return false }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge
        ]
        guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
            return false
        }
        guard let dest = CGImageDestinationCreateWithURL(tempOut as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            return false
        }
        let destOpts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, cgImg, destOpts as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private static func compressJPEGWithMagick(
        input: URL,
        tempOut: URL,
        targetEdge: Int,
        quality: Int,
        cancellation: CancellationToken
    ) async throws {
        if let magick = ToolPaths.find("magick") {
            let res = try await ProcessRunner.run(
                executable: magick,
                arguments: [
                    input.path,
                    "-auto-orient",
                    "-strip",
                    "-resize", "\(targetEdge)x\(targetEdge)>",
                    "-sampling-factor", "4:2:0",
                    "-interlace", "Plane",
                    "-quality", "\(quality)",
                    tempOut.path
                ],
                cancellation: cancellation
            )
            if res.exitCode == 0 { return }
        }

        // Fallback to native sips
        let res = try await ProcessRunner.run(
            executable: "/usr/bin/sips",
            arguments: [
                "-Z", "\(targetEdge)",
                "-s", "format", "jpeg",
                "-s", "formatOptions", "\(quality)",
                input.path,
                "--out", tempOut.path
            ],
            cancellation: cancellation
        )
        guard res.exitCode == 0 else {
            throw ToolError.executionFailed("JPEG 压缩失败")
        }
    }
}
