import Foundation

struct AudioProbeInfo {
    let durationSeconds: Double
    let channels: Int
    let sampleRate: Int
    let bitRate: Int
}

enum AudioCompressEngine {
    static func compressBatch(
        inputs: [URL],
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard !inputs.isEmpty else {
            throw ToolError.invalidInput("未选择音频文件")
        }

        var totalBefore: Int64 = 0
        var totalAfter: Int64 = 0
        let count = inputs.count

        for (idx, input) in inputs.enumerated() {
            if cancellation.isCancelled { throw ToolError.cancelled }
            let baseFrac = Double(idx) / Double(count)
            let slice = 1.0 / Double(count)

            let before = FileNaming.fileSize(input)
            let out = try await compressSingle(
                input: input,
                cancellation: cancellation
            ) { subPct, _ in
                let overall = min(0.99, baseFrac + subPct * slice)
                onProgress(overall, "正在压缩音频 (\(idx + 1)/\(count)) \(Int(overall * 100))%…")
            }
            let after = FileNaming.fileSize(out)
            totalBefore += before
            totalAfter += after
        }

        onProgress(1.0, "完成")
        return "音频压缩完成 (\(count)个): \(FileNaming.compressionSummary(before: totalBefore, after: totalAfter))"
    }

    static func compressSingle(
        input: URL,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let ffmpeg = try ToolPaths.require("ffmpeg")
        let info = await probeAudio(input)
        let lowerExt = input.pathExtension.lowercased()
        let parentDir = input.deletingLastPathComponent()
        let baseName = input.deletingPathExtension().lastPathComponent + "_min"
        let beforeSize = FileNaming.fileSize(input)

        let outExt: String
        var codecArgs: [String]
        let isMono = info.channels == 1

        switch lowerExt {
        case "mp3":
            outExt = "mp3"
            codecArgs = ["-c:a", "libmp3lame", "-b:a", isMono ? "80k" : "128k"]
        case "opus", "ogg":
            outExt = "opus"
            codecArgs = ["-c:a", "libopus", "-b:a", isMono ? "64k" : "96k"]
        default:
            outExt = "m4a"
            codecArgs = ["-c:a", "aac_at", "-b:a", isMono ? "80k" : "128k", "-movflags", "+faststart"]
        }

        if info.sampleRate > 48000 {
            codecArgs += ["-ar", "44100"]
        }
        if info.channels > 2 {
            codecArgs += ["-ac", "2"]
        }

        let targetURL = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: outExt)
        let tempURL = parentDir.appendingPathComponent(".t4e_aud_\(UUID().uuidString.prefix(8)).\(outExt)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var args: [String] = [
            "-y", "-hide_banner", "-nostats", "-loglevel", "error",
            "-progress", "pipe:1",
            "-i", input.path,
            "-vn"
        ]
        args += codecArgs
        args.append(tempURL.path)

        let totalUs = max(1.0, info.durationSeconds * 1_000_000.0)
        let res = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: args,
            cancellation: cancellation
        ) { line in
            if line.hasPrefix("out_time_us="),
               let val = Double(line.dropFirst("out_time_us=".count)),
               info.durationSeconds > 0 {
                onProgress(min(0.98, max(0.02, val / totalUs)), line)
            }
        }

        guard res.exitCode == 0, FileManager.default.fileExists(atPath: tempURL.path) else {
            throw ToolError.executionFailed("音频压缩失败: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
        }

        let afterSize = FileNaming.fileSize(tempURL)
        if beforeSize > 0 && afterSize >= beforeSize && lowerExt == outExt {
            try? FileManager.default.removeItem(at: tempURL)
            try FileManager.default.copyItem(at: input, to: targetURL)
            return targetURL
        }

        try FileManager.default.moveItem(at: tempURL, to: targetURL)
        return targetURL
    }

    private static func probeAudio(_ url: URL) async -> AudioProbeInfo {
        guard let ffprobe = ToolPaths.find("ffprobe"),
              let res = try? await ProcessRunner.run(
                  executable: ffprobe,
                  arguments: ["-v", "quiet", "-print_format", "json", "-show_format", "-show_streams", url.path]
              ),
              res.exitCode == 0,
              let data = res.stdout.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return AudioProbeInfo(durationSeconds: 0, channels: 2, sampleRate: 44100, bitRate: 0)
        }

        let format = json["format"] as? [String: Any]
        let duration = Double((format?["duration"] as? String) ?? "") ?? 0
        let formatBitrate = Int((format?["bit_rate"] as? String) ?? "") ?? 0

        let streams = (json["streams"] as? [[String: Any]]) ?? []
        let audioStream = streams.first { ($0["codec_type"] as? String) == "audio" }
        let channels = (audioStream?["channels"] as? Int) ?? 2
        let sampleRate = Int((audioStream?["sample_rate"] as? String) ?? "") ?? 44100
        let streamBitrate = Int((audioStream?["bit_rate"] as? String) ?? "") ?? formatBitrate

        return AudioProbeInfo(
            durationSeconds: duration,
            channels: max(1, channels),
            sampleRate: sampleRate,
            bitRate: streamBitrate
        )
    }
}
