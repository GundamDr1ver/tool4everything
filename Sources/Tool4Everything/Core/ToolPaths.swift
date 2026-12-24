import Foundation

enum ToolError: LocalizedError {
    case missingBinary(String)
    case invalidInput(String)
    case passwordRequired
    case wrongPassword
    case cancelled
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingBinary(let name):
            return "缺少依赖工具: \(name) (请通过 brew 安装)"
        case .invalidInput(let msg):
            return msg
        case .passwordRequired:
            return "需要输入密码"
        case .wrongPassword:
            return "密码错误或加密数据损坏"
        case .cancelled:
            return "已取消"
        case .executionFailed(let msg):
            return msg
        }
    }
}

enum ToolPaths {
    static let searchDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin"
    ]

    static var enrichedEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let existing = env["PATH"] ?? ""
        let combined = (searchDirectories + existing.split(separator: ":").map(String.init))
        var seen = Set<String>()
        let deduped = combined.filter { !$0.isEmpty && seen.insert($0).inserted }
        env["PATH"] = deduped.joined(separator: ":")
        env["COPYFILE_DISABLE"] = "1"
        env["LC_ALL"] = "en_US.UTF-8"
        env["LANG"] = "en_US.UTF-8"
        return env
    }

    static func find(_ name: String) -> String? {
        let fm = FileManager.default
        for dir in searchDirectories {
            let full = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let full = (String(dir) as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: full) {
                    return full
                }
            }
        }
        return nil
    }

    static func require(_ name: String) throws -> String {
        guard let path = find(name) else {
            throw ToolError.missingBinary(name)
        }
        return path
    }

    static func dependencyStatuses() -> [(name: String, path: String?)] {
        ["7zz", "unar", "lsar", "ffmpeg", "ffprobe", "pngquant", "cwebp", "magick", "openssl", "bsdtar", "zstd", "xz"]
            .map { ($0, find($0)) }
    }
}
