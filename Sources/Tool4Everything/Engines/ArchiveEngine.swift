import Foundation

enum ArchiveFormat: String, CaseIterable, Identifiable {
    case sevenZip = "7z"
    case zip = "zip"
    case tarZst = "tar.zst"
    case tarXz = "tar.xz"
    case tarGz = "tar.gz"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sevenZip: return "7Z"
        case .zip: return "ZIP"
        case .tarZst: return "TAR.ZST"
        case .tarXz: return "TAR.XZ"
        case .tarGz: return "TAR.GZ"
        }
    }

    var fileExtension: String { rawValue }

    var supportsNativeEncryptionAndSplit: Bool {
        switch self {
        case .sevenZip, .zip: return true
        case .tarZst, .tarXz, .tarGz: return false
        }
    }
}

struct ArchiveCompressOptions: Sendable {
    var format: ArchiveFormat
    var password: String
    var splitSizeMB: Int? // nil or <=0 means no split
}

enum ArchiveEngine {
    // MARK: - Compression

    static func compress(
        inputs: [URL],
        options: ArchiveCompressOptions,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        guard !inputs.isEmpty else {
            throw ToolError.invalidInput("未选择任何文件")
        }

        let parentDir = inputs[0].deletingLastPathComponent()
        let baseName: String = {
            if inputs.count == 1 {
                let u = inputs[0]
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
                return isDir.boolValue ? u.lastPathComponent : u.deletingPathExtension().lastPathComponent
            } else {
                let folderName = parentDir.lastPathComponent
                return (folderName.isEmpty || folderName == "/") ? "Archive" : folderName
            }
        }()

        let hasPassword = !options.password.isEmpty
        let splitMB = (options.splitSizeMB ?? 0) > 0 ? options.splitSizeMB : nil

        if options.format.supportsNativeEncryptionAndSplit {
            return try await compressWith7zz(
                inputs: inputs,
                parentDir: parentDir,
                baseName: baseName,
                format: options.format,
                password: hasPassword ? options.password : nil,
                splitMB: splitMB,
                cancellation: cancellation,
                onProgress: onProgress
            )
        } else {
            return try await compressTarStream(
                inputs: inputs,
                parentDir: parentDir,
                baseName: baseName,
                format: options.format,
                password: hasPassword ? options.password : nil,
                splitMB: splitMB,
                cancellation: cancellation,
                onProgress: onProgress
            )
        }
    }

    private static func compressWith7zz(
        inputs: [URL],
        parentDir: URL,
        baseName: String,
        format: ArchiveFormat,
        password: String?,
        splitMB: Int?,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let sevenZip = try ToolPaths.require("7zz")
        let targetURL = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: format.fileExtension)

        let stagedDir: URL?
        let workDir: URL
        let itemNames: [String]

        let allSameParent = inputs.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == parentDir.standardizedFileURL }
        if allSameParent {
            stagedDir = nil
            workDir = parentDir
            itemNames = inputs.map(\.lastPathComponent)
        } else {
            let tmp = parentDir.appendingPathComponent(".t4e_stage_\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            stagedDir = tmp
            workDir = tmp
            var names: [String] = []
            for item in inputs {
                let linkURL = tmp.appendingPathComponent(item.lastPathComponent)
                try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: item)
                names.append(item.lastPathComponent)
            }
            itemNames = names
        }
        defer {
            if let stagedDir {
                try? FileManager.default.removeItem(at: stagedDir)
            }
        }

        var args: [String] = ["a"]
        switch format {
        case .sevenZip:
            args += ["-t7z", "-mx=5"]
            if let password, !password.isEmpty {
                args += ["-p\(password)", "-mhe=on"]
            }
        case .zip:
            args += ["-tzip", "-mx=5"]
            if let password, !password.isEmpty {
                args += ["-p\(password)", "-mem=AES256"]
            }
        default:
            break
        }

        if let splitMB, splitMB > 0 {
            args.append("-v\(splitMB)m")
        }

        if stagedDir != nil {
            args.append("-snl")
        }

        args += ["-bsp1", "-y", "-xr!.DS_Store", "-xr!__MACOSX", targetURL.path, "--"]
        args += itemNames

        onProgress(0.05, "正在打包 \(targetURL.lastPathComponent)…")

        let result = try await ProcessRunner.run(
            executable: sevenZip,
            arguments: args,
            currentDirectory: workDir,
            cancellation: cancellation
        ) { line in
            if let pct = parse7zPercent(line) {
                onProgress(min(0.98, max(0.05, Double(pct) / 100.0)), "正在压缩 \(pct)%…")
            }
        }

        guard result.exitCode == 0 else {
            cleanupPartialArchive(targetURL)
            let detail = conciseError(from: result.stderr + "\n" + result.stdout)
            throw ToolError.executionFailed("压缩失败: \(detail)")
        }

        let firstVol = URL(fileURLWithPath: targetURL.path + ".001")
        let finalOutput = FileManager.default.fileExists(atPath: firstVol.path) ? firstVol : targetURL
        onProgress(1.0, "完成: \(finalOutput.lastPathComponent)")
        return finalOutput
    }

    private static func compressTarStream(
        inputs: [URL],
        parentDir: URL,
        baseName: String,
        format: ArchiveFormat,
        password: String?,
        splitMB: Int?,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let bsdtar = try ToolPaths.require("bsdtar")
        let finalExt = (password != nil) ? "\(format.fileExtension).enc" : format.fileExtension
        let targetURL = FileNaming.uniqueURL(in: parentDir, baseName: baseName, ext: finalExt)

        let tempBase = parentDir.appendingPathComponent(".t4e_tar_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let rawTarCompressed = tempBase.appendingPathComponent("payload.\(format.fileExtension)")
        let rawTar = tempBase.appendingPathComponent("payload.tar")

        onProgress(0.12, "正在归档 TAR…")

        // Build tar arguments preserving clean relative names
        var tarArgs: [String] = ["-cf", rawTar.path, "--exclude=.DS_Store", "--exclude=__MACOSX"]
        for item in inputs {
            let dir = item.deletingLastPathComponent().path
            tarArgs += ["-C", dir, item.lastPathComponent]
        }

        let tarRes = try await ProcessRunner.run(
            executable: bsdtar,
            arguments: tarArgs,
            cancellation: cancellation
        )
        guard tarRes.exitCode == 0 else {
            throw ToolError.executionFailed("TAR 打包失败: \(conciseError(from: tarRes.stderr))")
        }

        onProgress(0.45, "正在编码 \(format.displayName)…")

        switch format {
        case .tarZst:
            let zstd = try ToolPaths.require("zstd")
            let res = try await ProcessRunner.run(
                executable: zstd,
                arguments: ["-T0", "-3", "-q", "-f", rawTar.path, "-o", rawTarCompressed.path],
                cancellation: cancellation
            )
            guard res.exitCode == 0 else {
                throw ToolError.executionFailed("Zstandard 压缩失败: \(conciseError(from: res.stderr))")
            }
            try? FileManager.default.removeItem(at: rawTar)
        case .tarXz:
            let xz = try ToolPaths.require("xz")
            let res = try await ProcessRunner.run(
                executable: xz,
                arguments: ["-T0", "-6", "-f", rawTar.path],
                cancellation: cancellation
            )
            guard res.exitCode == 0 else {
                throw ToolError.executionFailed("XZ 压缩失败: \(conciseError(from: res.stderr))")
            }
        case .tarGz:
            let res = try await ProcessRunner.run(
                executable: "/usr/bin/gzip",
                arguments: ["-6", "-f", rawTar.path],
                cancellation: cancellation
            )
            guard res.exitCode == 0 else {
                throw ToolError.executionFailed("GZip 压缩失败: \(conciseError(from: res.stderr))")
            }
        default:
            break
        }

        var currentPayload = rawTarCompressed
        if !FileManager.default.fileExists(atPath: currentPayload.path) {
            // gzip produces payload.tar.gz, xz produces payload.tar.xz
            throw ToolError.executionFailed("未生成压缩归档文件")
        }

        if let password, !password.isEmpty {
            onProgress(0.75, "正在 AES-256 加密…")
            let openssl = try ToolPaths.require("openssl")
            let encFile = tempBase.appendingPathComponent("payload.enc")
            var env = ToolPaths.enrichedEnvironment
            env["T4E_PASS"] = password
            let encRes = try await ProcessRunner.run(
                executable: openssl,
                arguments: [
                    "enc", "-aes-256-cbc", "-md", "sha256", "-pbkdf2", "-iter", "100000", "-salt",
                    "-in", currentPayload.path,
                    "-out", encFile.path,
                    "-pass", "env:T4E_PASS"
                ],
                environment: env,
                cancellation: cancellation
            )
            guard encRes.exitCode == 0 else {
                throw ToolError.executionFailed("AES-256 加密失败: \(conciseError(from: encRes.stderr))")
            }
            try? FileManager.default.removeItem(at: currentPayload)
            currentPayload = encFile
        }

        if let splitMB, splitMB > 0 {
            let chunkBytes = Int64(splitMB) * 1024 * 1024
            let totalBytes = FileNaming.fileSize(currentPayload)
            if totalBytes > chunkBytes {
                onProgress(0.88, "正在切分分卷…")
                let firstPart = try splitFileIntoVolumes(source: currentPayload, baseDestination: targetURL, chunkBytes: chunkBytes, cancellation: cancellation)
                onProgress(1.0, "完成分卷: \(firstPart.lastPathComponent)")
                return firstPart
            }
        }

        try FileManager.default.moveItem(at: currentPayload, to: targetURL)
        onProgress(1.0, "完成: \(targetURL.lastPathComponent)")
        return targetURL
    }

    // MARK: - Extraction

    /// Deduplicates multi-volume selections and resolves head volume URLs.
    static func normalizeArchiveTargets(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var results: [URL] = []
        for url in urls {
            let head = resolveHeadVolume(for: url)
            let key = head.standardizedFileURL.path
            if seen.insert(key).inserted {
                results.append(head)
            }
        }
        return results
    }

    static func resolveHeadVolume(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let fm = FileManager.default

        // 1. .001, .002, ...
        if let range = name.range(of: #"\.\d{3}$"#, options: .regularExpression) {
            let prefix = String(name[..<range.lowerBound])
            let head = dir.appendingPathComponent(prefix + ".001")
            if fm.fileExists(atPath: head.path) {
                return head
            }
        }

        // 2. .z01, .z02 -> .zip
        if let range = name.range(of: #"\.z\d{2,}$"#, options: [.regularExpression, .caseInsensitive]) {
            let prefix = String(name[..<range.lowerBound])
            let head = dir.appendingPathComponent(prefix + ".zip")
            if fm.fileExists(atPath: head.path) {
                return head
            }
        }

        // 3. .part2.rar / .part02.rar -> .part1.rar / .part01.rar
        if let regex = try? NSRegularExpression(pattern: #"^(.*)\.part0*(\d+)\.rar$"#, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
           let baseRange = Range(match.range(at: 1), in: name),
           let numRange = Range(match.range(at: 2), in: name) {
            let prefix = String(name[baseRange])
            let digitsCount = name.distance(from: match.range(at: 2).lowerBound == NSNotFound ? name.startIndex : numRange.lowerBound, to: numRange.upperBound)
            _ = digitsCount
            // Check .part1.rar, .part01.rar, .part001.rar
            for candidate in ["\(prefix).part1.rar", "\(prefix).part01.rar", "\(prefix).part001.rar"] {
                let head = dir.appendingPathComponent(candidate)
                if fm.fileExists(atPath: head.path) {
                    return head
                }
            }
        }

        // 4. .r00, .r01 -> .rar
        if let range = name.range(of: #"\.r\d{2,}$"#, options: [.regularExpression, .caseInsensitive]) {
            let prefix = String(name[..<range.lowerBound])
            let head = dir.appendingPathComponent(prefix + ".rar")
            if fm.fileExists(atPath: head.path) {
                return head
            }
        }

        return url
    }

    static func checkNeedsPassword(_ rawURL: URL) async -> Bool {
        let url = resolveHeadVolume(for: rawURL)
        let lower = url.lastPathComponent.lowercased()

        // OpenSSL .enc or .enc.001
        if lower.hasSuffix(".enc") || lower.range(of: #"\.enc\.\d{3}$"#, options: .regularExpression) != nil {
            return true
        }
        if hasOpenSSLSaltedMagic(url) {
            return true
        }

        // RAR check via lsar
        if lower.hasSuffix(".rar") {
            if let lsar = ToolPaths.find("lsar") {
                if let res = try? await ProcessRunner.run(executable: lsar, arguments: ["-j", url.path]) {
                    if res.stdout.contains("\"XADIsEncrypted\": true")
                        || res.stdout.contains("\"XADIsEncrypted\":true")
                        || res.stderr.localizedCaseInsensitiveContains("password")
                        || res.stdout.localizedCaseInsensitiveContains("password") {
                        return true
                    }
                    if res.exitCode != 0 {
                        // Header-encrypted RAR fails listing without password
                        return true
                    }
                }
            }
        }

        // Plain tar/zst/xz/gz streams are not password encrypted unless .enc
        if isTarOrStreamArchive(lower) {
            return false
        }

        // 7zz check for 7z, zip, .001, etc.
        if let sevenZip = ToolPaths.find("7zz") {
            if let res = try? await ProcessRunner.run(
                executable: sevenZip,
                arguments: ["l", "-slt", "-p", "-y", url.path]
            ) {
                let combined = res.stdout + "\n" + res.stderr
                if combined.contains("Encrypted = +")
                    || combined.localizedCaseInsensitiveContains("Wrong password")
                    || combined.localizedCaseInsensitiveContains("Can not open encrypted archive") {
                    return true
                }
            }
        }

        return false
    }

    static func extract(
        archive rawURL: URL,
        password: String?,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let url = resolveHeadVolume(for: rawURL)
        let parentDir = url.deletingLastPathComponent()
        let baseName = archiveCleanBaseName(url.lastPathComponent)

        let stagingDir = parentDir.appendingPathComponent(".t4e_unpack_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        let lower = url.lastPathComponent.lowercased()
        onProgress(0.08, "正在解压 \(url.lastPathComponent)…")

        // Case 1: OpenSSL .enc or .enc.001
        if lower.hasSuffix(".enc") || lower.range(of: #"\.enc\.\d{3}$"#, options: .regularExpression) != nil || hasOpenSSLSaltedMagic(url) {
            guard let password, !password.isEmpty else {
                throw ToolError.passwordRequired
            }
            try await extractOpenSSLArchive(
                headURL: url,
                password: password,
                stagingDir: stagingDir,
                cancellation: cancellation,
                onProgress: onProgress
            )
        }
        // Case 2: Split tar.* (.tar.gz.001, .tar.zst.001, .tar.xz.001, .tar.bz2.001)
        else if isSplitTarStream(lower) {
            let tempAssembled = stagingDir.appendingPathComponent(".assembled_stream")
            try reassembleSplitVolumes(headURL: url, destination: tempAssembled, cancellation: cancellation)
            defer { try? FileManager.default.removeItem(at: tempAssembled) }
            let innerName = String(lower.dropLast(4)) // strip .001
            try await extractTarOrSingleStream(
                archiveFile: tempAssembled,
                logicalLowerName: innerName,
                stagingDir: stagingDir,
                cancellation: cancellation
            )
            try? FileManager.default.removeItem(at: tempAssembled)
        }
        // Case 3: Standard tar / tar.zst / tar.xz / tar.gz / tar.bz2
        else if isTarOrStreamArchive(lower) {
            try await extractTarOrSingleStream(
                archiveFile: url,
                logicalLowerName: lower,
                stagingDir: stagingDir,
                cancellation: cancellation
            )
        }
        // Case 4: RAR (single or multi-volume)
        else if lower.hasSuffix(".rar") {
            try await extractWithUnar(
                headURL: url,
                password: password,
                stagingDir: stagingDir,
                cancellation: cancellation,
                onProgress: onProgress
            )
        }
        // Case 5: 7z, zip, .001, gz, xz, bz2, etc.
        else {
            try await extractWith7zzOrUnar(
                headURL: url,
                password: password,
                stagingDir: stagingDir,
                cancellation: cancellation,
                onProgress: onProgress
            )
        }

        onProgress(0.95, "正在整理输出文件…")
        let finalURL = try finalizeStagingDirectory(stagingDir, in: parentDir, preferredName: baseName)
        succeeded = true
        onProgress(1.0, "解压完成: \(finalURL.lastPathComponent)")
        return finalURL
    }

    // MARK: - Internal Extraction Helpers

    private static func extractOpenSSLArchive(
        headURL: URL,
        password: String,
        stagingDir: URL,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let openssl = try ToolPaths.require("openssl")
        let lower = headURL.lastPathComponent.lowercased()

        let encryptedInput: URL
        var tempReassembled: URL?
        if lower.range(of: #"\.\d{3}$"#, options: .regularExpression) != nil {
            onProgress(0.18, "正在合并分卷…")
            let assembled = stagingDir.appendingPathComponent(".enc_assembled")
            try reassembleSplitVolumes(headURL: headURL, destination: assembled, cancellation: cancellation)
            encryptedInput = assembled
            tempReassembled = assembled
        } else {
            encryptedInput = headURL
        }
        defer {
            if let tempReassembled {
                try? FileManager.default.removeItem(at: tempReassembled)
            }
        }

        // Determine logical inner archive name
        var innerLogical = headURL.lastPathComponent
        if innerLogical.range(of: #"\.\d{3}$"#, options: .regularExpression) != nil {
            innerLogical = String(innerLogical.dropLast(4))
        }
        if innerLogical.lowercased().hasSuffix(".enc") {
            innerLogical = String(innerLogical.dropLast(4))
        }

        let decryptedFile = stagingDir.appendingPathComponent(".dec_\(innerLogical)")
        defer { try? FileManager.default.removeItem(at: decryptedFile) }

        onProgress(0.45, "正在解密 AES-256…")
        var env = ToolPaths.enrichedEnvironment
        env["T4E_PASS"] = password
        let res = try await ProcessRunner.run(
            executable: openssl,
            arguments: [
                "enc", "-d", "-aes-256-cbc", "-md", "sha256", "-pbkdf2", "-iter", "100000",
                "-in", encryptedInput.path,
                "-out", decryptedFile.path,
                "-pass", "env:T4E_PASS"
            ],
            environment: env,
            cancellation: cancellation
        )
        guard res.exitCode == 0 else {
            if res.stderr.localizedCaseInsensitiveContains("bad decrypt") {
                throw ToolError.wrongPassword
            }
            throw ToolError.executionFailed("解密失败: \(conciseError(from: res.stderr))")
        }

        if let tempReassembled {
            try? FileManager.default.removeItem(at: tempReassembled)
        }

        onProgress(0.75, "正在解包归档…")
        if isTarOrStreamArchive(innerLogical.lowercased()) {
            try await extractTarOrSingleStream(
                archiveFile: decryptedFile,
                logicalLowerName: innerLogical.lowercased(),
                stagingDir: stagingDir,
                cancellation: cancellation
            )
        } else {
            try await extractWith7zzOrUnar(
                headURL: decryptedFile,
                password: password,
                stagingDir: stagingDir,
                cancellation: cancellation,
                onProgress: onProgress
            )
        }
    }

    private static func extractTarOrSingleStream(
        archiveFile: URL,
        logicalLowerName: String,
        stagingDir: URL,
        cancellation: CancellationToken
    ) async throws {
        let bsdtar = try ToolPaths.require("bsdtar")
        if logicalLowerName.hasSuffix(".tar.zst") || logicalLowerName.hasSuffix(".tzst") {
            let zstd = try ToolPaths.require("zstd")
            let rawTar = stagingDir.appendingPathComponent(".temp_inner.tar")
            defer { try? FileManager.default.removeItem(at: rawTar) }
            let zRes = try await ProcessRunner.run(
                executable: zstd,
                arguments: ["-d", "-q", "-f", archiveFile.path, "-o", rawTar.path],
                cancellation: cancellation
            )
            guard zRes.exitCode == 0 else {
                throw ToolError.executionFailed("Zstd 解压失败: \(conciseError(from: zRes.stderr))")
            }
            let tRes = try await ProcessRunner.run(
                executable: bsdtar,
                arguments: ["-xf", rawTar.path, "-C", stagingDir.path],
                cancellation: cancellation
            )
            guard tRes.exitCode == 0 else {
                throw ToolError.executionFailed("TAR 解包失败: \(conciseError(from: tRes.stderr))")
            }
        } else if logicalLowerName.hasSuffix(".zst") {
            let zstd = try ToolPaths.require("zstd")
            let outName = String(archiveFile.lastPathComponent.dropLast(4))
            let outFile = stagingDir.appendingPathComponent(outName.isEmpty ? "output" : outName)
            let zRes = try await ProcessRunner.run(
                executable: zstd,
                arguments: ["-d", "-q", "-f", archiveFile.path, "-o", outFile.path],
                cancellation: cancellation
            )
            guard zRes.exitCode == 0 else {
                throw ToolError.executionFailed("Zstd 解压失败: \(conciseError(from: zRes.stderr))")
            }
        } else {
            let tRes = try await ProcessRunner.run(
                executable: bsdtar,
                arguments: ["-xf", archiveFile.path, "-C", stagingDir.path],
                cancellation: cancellation
            )
            guard tRes.exitCode == 0 else {
                throw ToolError.executionFailed("TAR 解包失败: \(conciseError(from: tRes.stderr))")
            }
        }
    }

    private static func extractWithUnar(
        headURL: URL,
        password: String?,
        stagingDir: URL,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let unar = try ToolPaths.require("unar")
        var args = ["-f", "-D", "-o", stagingDir.path]
        if let password, !password.isEmpty {
            args += ["-p", password]
        }
        args.append(headURL.path)

        let res = try await ProcessRunner.run(
            executable: unar,
            arguments: args,
            cancellation: cancellation
        ) { line in
            if let pct = parsePercentFloat(line) {
                onProgress(min(0.92, max(0.1, pct / 100.0)), "正在解压 \(Int(pct))%…")
            }
        }

        guard res.exitCode == 0 else {
            let combined = res.stdout + "\n" + res.stderr
            if combined.localizedCaseInsensitiveContains("password") || combined.localizedCaseInsensitiveContains("encrypted") {
                throw (password == nil || password?.isEmpty == true) ? ToolError.passwordRequired : ToolError.wrongPassword
            }
            throw ToolError.executionFailed("RAR 解压失败: \(conciseError(from: combined))")
        }
    }

    private static func extractWith7zzOrUnar(
        headURL: URL,
        password: String?,
        stagingDir: URL,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let sevenZip = try ToolPaths.require("7zz")
        let pwArg = "-p\(password ?? "")"
        let args = ["x", "-y", "-bsp1", pwArg, "-o\(stagingDir.path)", headURL.path]

        let res = try await ProcessRunner.run(
            executable: sevenZip,
            arguments: args,
            cancellation: cancellation
        ) { line in
            if let pct = parse7zPercent(line) {
                onProgress(min(0.92, max(0.08, Double(pct) / 100.0)), "正在解压 \(pct)%…")
            }
        }

        if res.exitCode == 0 {
            return
        }

        let combined = res.stdout + "\n" + res.stderr
        if combined.localizedCaseInsensitiveContains("Wrong password")
            || combined.localizedCaseInsensitiveContains("Can not open encrypted archive")
            || combined.localizedCaseInsensitiveContains("Data Error in encrypted file") {
            throw (password == nil || password?.isEmpty == true) ? ToolError.passwordRequired : ToolError.wrongPassword
        }

        // Fallback to unar for legacy encoding / special zip formats
        if ToolPaths.find("unar") != nil {
            try await extractWithUnar(
                headURL: headURL,
                password: password,
                stagingDir: stagingDir,
                cancellation: cancellation,
                onProgress: onProgress
            )
            return
        }

        throw ToolError.executionFailed("解压失败: \(conciseError(from: combined))")
    }

    // MARK: - Split & Staging Utilities

    private static func splitFileIntoVolumes(
        source: URL,
        baseDestination: URL,
        chunkBytes: Int64,
        cancellation: CancellationToken
    ) throws -> URL {
        let readHandle = try FileHandle(forReadingFrom: source)
        defer { try? readHandle.close() }

        var partIndex = 1
        var firstPartURL: URL?
        let bufferSize = 4 * 1024 * 1024 // 4 MB I/O buffer

        while true {
            if cancellation.isCancelled {
                throw ToolError.cancelled
            }
            let partName = String(format: "%@.%03d", baseDestination.lastPathComponent, partIndex)
            let partURL = baseDestination.deletingLastPathComponent().appendingPathComponent(partName)
            var remainingInChunk = chunkBytes
            var wroteAny = false
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            let writeHandle = try FileHandle(forWritingTo: partURL)

            while remainingInChunk > 0 {
                let toRead = Int(min(Int64(bufferSize), remainingInChunk))
                let data = try readHandle.read(upToCount: toRead) ?? Data()
                if data.isEmpty { break }
                try writeHandle.write(contentsOf: data)
                wroteAny = true
                remainingInChunk -= Int64(data.count)
            }
            try writeHandle.close()

            if !wroteAny {
                try? FileManager.default.removeItem(at: partURL)
                break
            }
            if firstPartURL == nil {
                firstPartURL = partURL
            }
            if remainingInChunk > 0 {
                break
            }
            partIndex += 1
        }

        guard let firstPartURL else {
            throw ToolError.executionFailed("分卷写入失败")
        }
        return firstPartURL
    }

    private static func reassembleSplitVolumes(
        headURL: URL,
        destination: URL,
        cancellation: CancellationToken
    ) throws {
        let dir = headURL.deletingLastPathComponent()
        let name = headURL.lastPathComponent
        guard let range = name.range(of: #"\.\d{3}$"#, options: .regularExpression) else {
            throw ToolError.invalidInput("无效的分卷文件名: \(name)")
        }
        let prefix = String(name[..<range.lowerBound])

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let writeHandle = try FileHandle(forWritingTo: destination)
        defer { try? writeHandle.close() }

        var idx = 1
        while true {
            if cancellation.isCancelled {
                throw ToolError.cancelled
            }
            let partURL = dir.appendingPathComponent(String(format: "%@.%03d", prefix, idx))
            guard FileManager.default.fileExists(atPath: partURL.path) else {
                if idx == 1 {
                    throw ToolError.invalidInput("找不到首个分卷: \(partURL.lastPathComponent)")
                }
                break
            }
            let readHandle = try FileHandle(forReadingFrom: partURL)
            while let chunk = try readHandle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty {
                try writeHandle.write(contentsOf: chunk)
            }
            try readHandle.close()
            idx += 1
        }
    }

    private static func finalizeStagingDirectory(
        _ stagingDir: URL,
        in parentDir: URL,
        preferredName: String
    ) throws -> URL {
        let fm = FileManager.default
        // Remove hidden staging dot-files and macOS metadata junk
        let allItems = try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)
        for item in allItems {
            let n = item.lastPathComponent
            if n == ".DS_Store" || n == "__MACOSX" || n.hasPrefix(".t4e_") || n.hasPrefix(".enc_") || n.hasPrefix(".dec_") || n.hasPrefix(".temp_") || n == ".assembled_stream" {
                try? fm.removeItem(at: item)
            }
        }

        let remaining = try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)
        if remaining.isEmpty {
            try? fm.removeItem(at: stagingDir)
            throw ToolError.executionFailed("压缩包为空")
        }

        if remaining.count == 1 {
            let single = remaining[0]
            var isDir: ObjCBool = false
            fm.fileExists(atPath: single.path, isDirectory: &isDir)
            let dest: URL
            if isDir.boolValue {
                dest = FileNaming.uniqueURL(in: parentDir, baseName: single.lastPathComponent, ext: "")
            } else {
                let ext = single.pathExtension
                let base = ext.isEmpty ? single.lastPathComponent : single.deletingPathExtension().lastPathComponent
                dest = FileNaming.uniqueURL(in: parentDir, baseName: base, ext: ext)
            }
            try fm.moveItem(at: single, to: dest)
            try? fm.removeItem(at: stagingDir)
            return dest
        } else {
            let folderDest = FileNaming.uniqueURL(in: parentDir, baseName: preferredName.isEmpty ? "Extracted" : preferredName, ext: "")
            try fm.moveItem(at: stagingDir, to: folderDest)
            return folderDest
        }
    }

    private static func archiveCleanBaseName(_ filename: String) -> String {
        var name = filename
        let patterns = [
            #"\.\d{3}$"#,
            #"\.part\d+\.rar$"#,
            #"\.z\d{2,}$"#,
            #"\.r\d{2,}$"#,
            #"\.enc$"#,
            #"\.tar\.(gz|xz|zst|bz2|lz4)$"#,
            #"\.(7z|zip|rar|tar|tgz|txz|tzst|tbz2|gz|xz|zst|bz2)$"#
        ]
        for pattern in patterns {
            if let range = name.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                name = String(name[..<range.lowerBound])
            }
        }
        return name.isEmpty ? "Extracted" : name
    }

    private static func isSplitTarStream(_ lower: String) -> Bool {
        lower.range(of: #"\.(tar\.(gz|xz|zst|bz2)|tgz|txz|tzst|tbz2)\.\d{3}$"#, options: .regularExpression) != nil
    }

    private static func isTarOrStreamArchive(_ lower: String) -> Bool {
        let suffixes = [".tar", ".tar.gz", ".tgz", ".tar.xz", ".txz", ".tar.zst", ".tzst", ".tar.bz2", ".tbz2", ".zst"]
        return suffixes.contains { lower.hasSuffix($0) }
    }

    private static func hasOpenSSLSaltedMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let magic = try? handle.read(upToCount: 8), magic.count == 8 else { return false }
        return String(data: magic, encoding: .ascii) == "Salted__"
    }

    private static func cleanupPartialArchive(_ base: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: base)
        let dir = base.deletingLastPathComponent()
        let prefix = base.lastPathComponent + "."
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix(prefix) {
                try? fm.removeItem(at: item)
            }
        }
    }

    private static func parse7zPercent(_ line: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d{1,3})%"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line),
              let val = Int(line[range]) else {
            return nil
        }
        return min(100, max(0, val))
    }

    private static func parsePercentFloat(_ line: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d{1,3}(?:\.\d+)?)%"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line),
              let val = Double(line[range]) else {
            return nil
        }
        return min(100.0, max(0.0, val))
    }

    private static func conciseError(from raw: String) -> String {
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let errLine = lines.last(where: { $0.localizedCaseInsensitiveContains("error") || $0.localizedCaseInsensitiveContains("fail") }) {
            return String(errLine.prefix(120))
        }
        return String((lines.last ?? "未知错误").prefix(120))
    }
}
