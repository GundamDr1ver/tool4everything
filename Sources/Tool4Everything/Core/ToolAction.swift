import Foundation
import UniformTypeIdentifiers

enum ToolActionID: String, CaseIterable, Identifiable {
    case archiveCompress = "archive.compress"
    case archiveExtract = "archive.extract"
    case imageCompress = "media.compress.image"
    case imageMosaic = "image.mosaic"
    case audioCompress = "media.compress.audio"
    case videoCompress = "media.compress.video"
    case videoCrop = "video.crop"

    var id: String { rawValue }
}

struct ToolActionDescriptor: Identifiable {
    let id: ToolActionID
    let menuTitle: String
    let subtitle: String
    let systemImageName: String
    let automatorInputType: String
    let baseUTIs: [String]
    let extraExtensions: [String]

    var workflowBundleName: String {
        "\(menuTitle).workflow"
    }

    var bundleIdentifier: String {
        "com.tool4everything.quickaction.\(id.rawValue)"
    }

    func resolvedSendFileTypes() -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()

        func appendUnique(_ uti: String) {
            guard !uti.isEmpty, seen.insert(uti).inserted else { return }
            ordered.append(uti)
        }

        for base in baseUTIs {
            appendUnique(base)
        }

        for ext in extraExtensions {
            let registered = UTType.types(tag: ext, tagClass: .filenameExtension, conformingTo: nil)
            for t in registered {
                appendUnique(t.identifier)
            }
            if let dyn = UTType(filenameExtension: ext) {
                appendUnique(dyn.identifier)
            }
        }
        return ordered
    }
}

enum ActionRegistry {
    /// Central registry for long-term iteration: append a descriptor here to expose a new Finder Quick Action.
    static let all: [ToolActionDescriptor] = [
        ToolActionDescriptor(
            id: .archiveCompress,
            menuTitle: "T4E · 压缩打包",
            subtitle: "5种格式 (7z/zip/tar.zst/tar.xz/tar.gz)，支持加密与分卷",
            systemImageName: "archivebox",
            automatorInputType: "com.apple.Automator.fileSystemObject",
            baseUTIs: ["public.item"],
            extraExtensions: []
        ),
        ToolActionDescriptor(
            id: .archiveExtract,
            menuTitle: "T4E · 解压文件",
            subtitle: "自动识别常见压缩包、加密包与多卷分卷包",
            systemImageName: "tray.and.arrow.up",
            automatorInputType: "com.apple.Automator.fileSystemObject",
            baseUTIs: [
                "public.archive",
                "public.zip-archive",
                "org.gnu.gnu-tar-archive",
                "public.tar-archive",
                "org.7-zip.7-zip-archive",
                "com.rarlab.rar-archive"
            ],
            extraExtensions: [
                "7z", "zip", "rar", "tar", "gz", "tgz", "xz", "txz",
                "zst", "tzst", "bz2", "tbz2", "enc",
                "001", "002", "003", "z01", "z02", "r00", "r01"
            ]
        ),
        ToolActionDescriptor(
            id: .imageCompress,
            menuTitle: "T4E · 图片体积压缩",
            subtitle: "感知图中文字与人脸清晰底线的极限体积压缩",
            systemImageName: "photo",
            automatorInputType: "com.apple.Automator.fileSystemObject.image",
            baseUTIs: ["public.image"],
            extraExtensions: ["png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "tiff"]
        ),
        ToolActionDescriptor(
            id: .imageMosaic,
            menuTitle: "T4E · 图片马赛克",
            subtitle: "scale-down 缩放平移浏览与涂抹打码，支持覆盖或同路径保存",
            systemImageName: "checkerboard.rectangle",
            automatorInputType: "com.apple.Automator.fileSystemObject.image",
            baseUTIs: ["public.image"],
            extraExtensions: ["png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "tiff"]
        ),
        ToolActionDescriptor(
            id: .audioCompress,
            menuTitle: "T4E · 音频体积压缩",
            subtitle: "流媒体 128kbps 听感无损级最小体积压缩",
            systemImageName: "waveform",
            automatorInputType: "com.apple.Automator.fileSystemObject.music",
            baseUTIs: ["public.audio"],
            extraExtensions: ["mp3", "wav", "flac", "m4a", "aac", "ogg", "opus", "aiff", "wma", "caf"]
        ),
        ToolActionDescriptor(
            id: .videoCompress,
            menuTitle: "T4E · 视频体积压缩",
            subtitle: "保障场景行为与人脸清晰可辨的 HEVC 极限压缩",
            systemImageName: "film",
            automatorInputType: "com.apple.Automator.fileSystemObject.movie",
            baseUTIs: ["public.movie", "public.video"],
            extraExtensions: ["mp4", "mov", "mkv", "webm", "avi", "flv", "m4v", "ts"]
        ),
        ToolActionDescriptor(
            id: .videoCrop,
            menuTitle: "T4E · 视频画面裁切",
            subtitle: "保留原码率与格式，手动框选区域并覆盖或导出",
            systemImageName: "crop",
            automatorInputType: "com.apple.Automator.fileSystemObject.movie",
            baseUTIs: ["public.movie", "public.video"],
            extraExtensions: ["mp4", "mov", "mkv", "webm", "avi", "m4v"]
        )
    ]

    static func descriptor(for id: ToolActionID) -> ToolActionDescriptor? {
        all.first { $0.id == id }
    }
}
