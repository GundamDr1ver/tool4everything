import Foundation

enum FileNaming {
    static func uniqueURL(in directory: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let cleanExt = ext.hasPrefix(".") ? String(ext.dropFirst()) : ext
        func makeURL(index: Int) -> URL {
            let suffix = index == 1 ? "" : "_\(index)"
            let fileName = cleanExt.isEmpty ? "\(baseName)\(suffix)" : "\(baseName)\(suffix).\(cleanExt)"
            return directory.appendingPathComponent(fileName)
        }
        var idx = 1
        while true {
            let candidate = makeURL(index: idx)
            // Also check .001 split collision
            let splitCandidate = directory.appendingPathComponent(candidate.lastPathComponent + ".001")
            if !fm.fileExists(atPath: candidate.path) && !fm.fileExists(atPath: splitCandidate.path) {
                return candidate
            }
            idx += 1
        }
    }

    static func fileSize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for case let fileURL as URL in enumerator {
                if let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   vals.isRegularFile == true,
                   let s = vals.fileSize {
                    total += Int64(s)
                }
            }
        }
        return total
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    static func compressionSummary(before: Int64, after: Int64) -> String {
        guard before > 0 else { return formatBytes(after) }
        let ratio = Double(before - after) / Double(before) * 100.0
        let sign = ratio >= 0 ? "-" : "+"
        return "\(formatBytes(before)) → \(formatBytes(after)) (\(sign)\(Int(abs(ratio).rounded()))%)"
    }

    static func atomicReplace(original: URL, with tempFile: URL) throws {
        let fm = FileManager.default
        _ = try fm.replaceItemAt(original, withItemAt: tempFile, backupItemName: nil, options: [.usingNewMetadataOnly])
    }
}
