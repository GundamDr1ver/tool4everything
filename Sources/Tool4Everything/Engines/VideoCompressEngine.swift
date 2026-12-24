import Foundation

enum VideoCompressEngine {
    static func compressBatch(
        inputs: [URL],
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> String {
        guard !inputs.isEmpty else {
            throw ToolError.invalidInput("未选择视频文件")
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
                onProgress(overall, "正在压缩视频 (\(idx + 1)/\(count)) \(Int(overall * 100))%…")
            }
            let after = FileNaming.fileSize(out)
            totalBefore += before
            totalAfter += after
        }

        onProgress(1.0, "完成")
        return "视频压缩完成 (\(count)个): \(FileNaming.compressionSummary(before: totalBefore, after: totalAfter))"
    }

    /// Compresses video to minimum size while keeping human faces, objects, scenes, and actions clearly identifiable:
    /// - Caps resolution to max 720p short-edge / 1280p long-edge (even dimensions, rotation-aware)
    /// - Caps high frame rates (>30fps) to 30fps
    /// - Encodes HEVC (libx265 CRF 30, hvc1 QuickTime/Finder compatible) + 96kbps AAC audio
    static func compressSingle(
        input: URL,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let ffmpeg = try ToolPaths.require("ffmpeg")
        let meta = try await VideoCropEngine.probeVideo(url: input)

        let parentDir = input.deletingLastPathComponent()
        let baseName = input.deletingPathExtension().lastPathComponent + "_min"
        let targetURL = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: "mp4")
        let tempURL = parentDir.appendingPathComponent(".t4e_vid_\(UUID().uuidString.prefix(8)).mp4")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let beforeSize = FileNaming.fileSize(input)

        // Compute target even display dimensions capped at 1280x720 (or 720x1280 for portrait)
        let srcW = Double(max(2, meta.displayWidth))
        let srcH = Double(max(2, meta.displayHeight))
        let longEdge = max(srcW, srcH)
        let shortEdge = min(srcW, srcH)

        var scale = 1.0
        if shortEdge > 720.0 {
            scale = min(scale, 720.0 / shortEdge)
        }
        if longEdge * scale > 1280.0 {
            scale = min(scale, 1280.0 / longEdge)
        }

        let targetW = max(2, Int((srcW * scale / 2.0).rounded()) * 2)
        let targetH = max(2, Int((srcH * scale / 2.0).rounded()) * 2)

        var filters: [String] = []
        if targetW != meta.displayWidth || targetH != meta.displayHeight {
            filters.append("scale=\(targetW):\(targetH):flags=lanczos")
        } else if meta.displayWidth % 2 != 0 || meta.displayHeight % 2 != 0 {
            filters.append("scale=trunc(iw/2)*2:trunc(ih/2)*2")
        }
        if meta.fps > 31.0 {
            filters.append("fps=30")
        }

        var args: [String] = [
            "-y", "-hide_banner", "-nostats", "-loglevel", "error",
            "-progress", "pipe:1",
            "-i", input.path
        ]
        if !filters.isEmpty {
            args += ["-vf", filters.joined(separator: ",")]
        }

        let preset = meta.durationSeconds > 600 ? "veryfast" : "fast"
        args += [
            "-c:v", "libx265",
            "-preset", preset,
            "-crf", "30",
            "-pix_fmt", "yuv420p",
            "-tag:v", "hvc1",
            "-movflags", "+faststart"
        ]

        if meta.hasAudio {
            let audioBitrate = meta.audioChannels == 1 ? "64k" : "96k"
            args += ["-c:a", "aac_at", "-b:a", audioBitrate]
            if meta.audioChannels > 2 {
                args += ["-ac", "2"]
            }
        } else {
            args.append("-an")
        }

        args.append(tempURL.path)

        let totalUs = max(1.0, meta.durationSeconds * 1_000_000.0)
        let res = try await ProcessRunner.run(
            executable: ffmpeg,
            arguments: args,
            cancellation: cancellation
        ) { line in
            if line.hasPrefix("out_time_us="),
               let val = Double(line.dropFirst("out_time_us=".count)),
               meta.durationSeconds > 0 {
                onProgress(min(0.98, max(0.02, val / totalUs)), line)
            }
        }

        guard res.exitCode == 0, FileManager.default.fileExists(atPath: tempURL.path) else {
            throw ToolError.executionFailed("视频压缩失败: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))")
        }

        let afterSize = FileNaming.fileSize(tempURL)
        if beforeSize > 0 && afterSize >= beforeSize && input.pathExtension.lowercased() == "mp4" {
            try? FileManager.default.removeItem(at: tempURL)
            try FileManager.default.copyItem(at: input, to: targetURL)
            return targetURL
        }

        try FileManager.default.moveItem(at: tempURL, to: targetURL)
        return targetURL
    }
}
