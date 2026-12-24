import Foundation
import AVFoundation
import CoreGraphics

struct VideoMetadata: Sendable {
    let url: URL
    let rawWidth: Int
    let rawHeight: Int
    let rotationDegrees: Int
    let displayWidth: Int
    let displayHeight: Int
    let durationSeconds: Double
    let fps: Double
    let videoCodec: String
    let videoBitrate: Int // bits per second
    let hasAudio: Bool
    let audioChannels: Int
    let containerExt: String
}

struct PixelCropRect: Sendable, Equatable {
    var x: Int
    var y: Int
    var width: Int
    var height: Int

    func clampedEven(maxWidth: Int, maxHeight: Int) -> PixelCropRect {
        let evenMaxW = max(16, (maxWidth / 2) * 2)
        let evenMaxH = max(16, (maxHeight / 2) * 2)

        var w = max(16, min(evenMaxW, (width / 2) * 2))
        var h = max(16, min(evenMaxH, (height / 2) * 2))
        var cx = max(0, min(maxWidth - w, (x / 2) * 2))
        var cy = max(0, min(maxHeight - h, (y / 2) * 2))

        if cx + w > maxWidth {
            w = max(16, ((maxWidth - cx) / 2) * 2)
        }
        if cy + h > maxHeight {
            h = max(16, ((maxHeight - cy) / 2) * 2)
        }
        cx = max(0, cx)
        cy = max(0, cy)
        return PixelCropRect(x: cx, y: cy, width: w, height: h)
    }
}

enum VideoCropSaveMode: Sendable {
    case overwrite
    case exportSameDirectory
}

enum VideoCropEngine {
    static func probeVideo(url: URL) async throws -> VideoMetadata {
        let ffprobe = try ToolPaths.require("ffprobe")
        let res = try await ProcessRunner.run(
            executable: ffprobe,
            arguments: ["-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", url.path]
        )
        guard res.exitCode == 0,
              let data = res.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ToolError.executionFailed("无法读取视频信息: \(url.lastPathComponent)")
        }

        let streams = (json["streams"] as? [[String: Any]]) ?? []
        guard let vStream = streams.first(where: { ($0["codec_type"] as? String) == "video" }) else {
            throw ToolError.invalidInput("文件中未找到视频流: \(url.lastPathComponent)")
        }

        let rawW = (vStream["width"] as? Int) ?? 0
        let rawH = (vStream["height"] as? Int) ?? 0
        guard rawW > 0, rawH > 0 else {
            throw ToolError.invalidInput("无效的视频分辨率")
        }

        // Parse rotation from tags.rotate or side_data_list displaymatrix
        var rotation = 0
        if let tags = vStream["tags"] as? [String: Any],
           let rotStr = tags["rotate"] as? String,
           let rotVal = Int(rotStr) {
            rotation = rotVal
        }
        if rotation == 0, let sideData = vStream["side_data_list"] as? [[String: Any]] {
            for item in sideData {
                if let r = item["rotation"] as? Int {
                    rotation = r
                    break
                } else if let rDouble = item["rotation"] as? Double {
                    rotation = Int(rDouble.rounded())
                    break
                }
            }
        }

        let normRot = ((rotation % 360) + 360) % 360
        let isSwapped = (normRot == 90 || normRot == 270)
        let dispW = isSwapped ? rawH : rawW
        let dispH = isSwapped ? rawW : rawH

        let format = json["format"] as? [String: Any]
        let duration = Double((format?["duration"] as? String) ?? (vStream["duration"] as? String) ?? "") ?? 0
        let formatBitrate = Int((format?["bit_rate"] as? String) ?? "") ?? 0

        let aStream = streams.first { ($0["codec_type"] as? String) == "audio" }
        let hasAudio = (aStream != nil)
        let audioChannels = (aStream?["channels"] as? Int) ?? 2
        let audioBitrate = Int((aStream?["bit_rate"] as? String) ?? "") ?? (hasAudio ? 128_000 : 0)

        var videoBitrate = Int((vStream["bit_rate"] as? String) ?? "") ?? 0
        if videoBitrate <= 0 {
            if formatBitrate > audioBitrate + 50_000 {
                videoBitrate = formatBitrate - audioBitrate
            } else if duration > 0 {
                let bytes = Double(FileNaming.fileSize(url))
                let estTotal = Int((bytes * 8.0) / duration)
                videoBitrate = max(500_000, estTotal - audioBitrate)
            } else {
                videoBitrate = 4_000_000
            }
        }

        let fpsStr = (vStream["avg_frame_rate"] as? String) ?? (vStream["r_frame_rate"] as? String) ?? "30/1"
        let fps = parseRationalFPS(fpsStr)
        let codec = ((vStream["codec_name"] as? String) ?? "h264").lowercased()
        let ext = url.pathExtension.isEmpty ? "mp4" : url.pathExtension.lowercased()

        return VideoMetadata(
            url: url,
            rawWidth: rawW,
            rawHeight: rawH,
            rotationDegrees: normRot,
            displayWidth: dispW,
            displayHeight: dispH,
            durationSeconds: duration,
            fps: fps,
            videoCodec: codec,
            videoBitrate: videoBitrate,
            hasAudio: hasAudio,
            audioChannels: audioChannels,
            containerExt: ext
        )
    }

    static func cropVideo(
        metadata: VideoMetadata,
        crop: PixelCropRect,
        saveMode: VideoCropSaveMode,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let ffmpeg = try ToolPaths.require("ffmpeg")
        let safeCrop = crop.clampedEven(maxWidth: metadata.displayWidth, maxHeight: metadata.displayHeight)

        let input = metadata.url
        let parentDir = input.deletingLastPathComponent()
        let ext = metadata.containerExt
        let tempURL = parentDir.appendingPathComponent(".t4e_crop_\(UUID().uuidString.prefix(8)).\(ext)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let cropFilter = "crop=\(safeCrop.width):\(safeCrop.height):\(safeCrop.x):\(safeCrop.y)"
        let targetBitrate = max(200_000, metadata.videoBitrate)
        let maxRate = Int(Double(targetBitrate) * 1.25)
        let bufSize = targetBitrate * 2

        var args: [String] = [
            "-y", "-hide_banner", "-nostats", "-loglevel", "error",
            "-progress", "pipe:1",
            "-i", input.path,
            "-vf", cropFilter
        ]

        args += encoderArguments(for: metadata.videoCodec, containerExt: ext, bitrate: targetBitrate, maxRate: maxRate, bufSize: bufSize)

        if ["mp4", "mov", "m4v"].contains(ext) {
            args += ["-movflags", "+faststart"]
        }

        if metadata.hasAudio {
            args += ["-c:a", "copy"]
        } else {
            args.append("-an")
        }

        args.append(tempURL.path)

        let totalUs = max(1.0, metadata.durationSeconds * 1_000_000.0)
        onProgress(0.03, "正在按原码率裁切 (\(safeCrop.width)×\(safeCrop.height))…")

        var res = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: args,
            cancellation: cancellation
        ) { line in
            if line.hasPrefix("out_time_us="),
               let val = Double(line.dropFirst("out_time_us=".count)),
               metadata.durationSeconds > 0 {
                let pct = min(0.98, max(0.03, val / totalUs))
                onProgress(pct, "正在裁切视频 \(Int(pct * 100))%…")
            }
        }

        // Fallback if -c:a copy fails in exotic container combinations
        if res.exitCode != 0 && metadata.hasAudio {
            var retryArgs = args.filter { $0 != "copy" }
            if let idx = retryArgs.firstIndex(of: "-c:a") {
                retryArgs.insert("aac", at: idx + 1)
            }
            res = try await ProcessRunner.run(
                executable: ffmpeg,
                arguments: retryArgs,
                cancellation: cancellation
            )
        }

        guard res.exitCode == 0,
              FileManager.default.fileExists(atPath: tempURL.path),
              FileNaming.fileSize(tempURL) > 0 else {
            throw ToolError.executionFailed("视频裁切失败: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
        }

        switch saveMode {
        case .overwrite:
            try FileNaming.atomicReplace(original: input, with: tempURL)
            onProgress(1.0, "已覆盖原视频: \(input.lastPathComponent)")
            return input
        case .exportSameDirectory:
            let baseName = input.deletingPathExtension().lastPathComponent + "_cropped"
            let dest = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: ext)
            try FileManager.default.moveItem(at: tempURL, to: dest)
            onProgress(1.0, "已导出: \(dest.lastPathComponent)")
            return dest
        }
    }

    private static func encoderArguments(
        for sourceCodec: String,
        containerExt: String,
        bitrate: Int,
        maxRate: Int,
        bufSize: Int
    ) -> [String] {
        let rateFlags = ["-b:v", "\(bitrate)", "-maxrate", "\(maxRate)", "-bufsize", "\(bufSize)"]

        switch sourceCodec {
        case "hevc", "h265":
            var out = ["-c:v", "libx265", "-preset", "fast", "-pix_fmt", "yuv420p"] + rateFlags
            if ["mp4", "mov", "m4v"].contains(containerExt) {
                out += ["-tag:v", "hvc1"]
            }
            return out
        case "vp9":
            return ["-c:v", "libvpx-vp9", "-b:v", "\(bitrate)", "-row-mt", "1"]
        case "av1":
            return ["-c:v", "libsvtav1", "-preset", "8", "-b:v", "\(bitrate)"]
        case "prores":
            return ["-c:v", "prores_ks", "-profile:v", "2"]
        case "mpeg4":
            return ["-c:v", "mpeg4"] + rateFlags
        default:
            if containerExt == "webm" {
                return ["-c:v", "libvpx-vp9", "-b:v", "\(bitrate)", "-row-mt", "1"]
            }
            return ["-c:v", "libx264", "-preset", "fast", "-pix_fmt", "yuv420p"] + rateFlags
        }
    }

    private static func parseRationalFPS(_ raw: String) -> Double {
        let parts = raw.split(separator: "/")
        if parts.count == 2,
           let num = Double(parts[0]),
           let den = Double(parts[1]),
           den > 0 {
            let val = num / den
            return (val.isFinite && val > 0) ? val : 30.0
        }
        return Double(raw) ?? 30.0
    }
}
