import AppKit
import SwiftUI
import Foundation

struct CLIInvocation {
    var action: ToolActionID?
    var installQuickActions: Bool = false
    var uninstallQuickActions: Bool = false
    var explicitAppBin: String?
    var headless: Bool = false
    var format: ArchiveFormat = .sevenZip
    var password: String = ""
    var splitSizeMB: Int?
    var cropSpec: PixelCropRect?
    var cropSaveMode: VideoCropSaveMode = .exportSameDirectory
    var files: [URL] = []

    static func parse(_ args: [String]) -> CLIInvocation {
        var inv = CLIInvocation()
        var idx = 1
        var afterDoubleDash = false

        while idx < args.count {
            let arg = args[idx]
            if afterDoubleDash {
                inv.files.append(URL(fileURLWithPath: arg))
                idx += 1
                continue
            }

            switch arg {
            case "--":
                afterDoubleDash = true
            case "--action":
                if idx + 1 < args.count {
                    inv.action = ToolActionID(rawValue: args[idx + 1])
                    idx += 1
                }
            case "--install-services":
                inv.installQuickActions = true
            case "--uninstall-services":
                inv.uninstallQuickActions = true
            case "--app-bin":
                if idx + 1 < args.count {
                    inv.explicitAppBin = args[idx + 1]
                    idx += 1
                }
            case "--headless":
                inv.headless = true
            case "--format":
                if idx + 1 < args.count, let fmt = ArchiveFormat(rawValue: args[idx + 1]) {
                    inv.format = fmt
                    idx += 1
                }
            case "--password":
                if idx + 1 < args.count {
                    inv.password = args[idx + 1]
                    idx += 1
                }
            case "--split-mb":
                if idx + 1 < args.count {
                    inv.splitSizeMB = Int(args[idx + 1])
                    idx += 1
                }
            case "--crop", "--mosaic-rect":
                // x,y,w,h
                if idx + 1 < args.count {
                    let parts = args[idx + 1].split(separator: ",").compactMap { Int($0) }
                    if parts.count == 4 {
                        inv.cropSpec = PixelCropRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
                    }
                    idx += 1
                }
            case "--mode":
                if idx + 1 < args.count {
                    inv.cropSaveMode = (args[idx + 1] == "overwrite") ? .overwrite : .exportSameDirectory
                    idx += 1
                }
            default:
                if !arg.hasPrefix("-psn_") && FileManager.default.fileExists(atPath: arg) {
                    inv.files.append(URL(fileURLWithPath: arg))
                }
            }
            idx += 1
        }
        return inv
    }
}

@MainActor
final class AppCoordinator: NSObject, NSApplicationDelegate {
    private let invocation: CLIInvocation
    private let windowController = MinimalWindowController()
    private var cancellation = CancellationToken()
    private var isTerminating = false

    init(invocation: CLIInvocation) {
        self.invocation = invocation
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let action = invocation.action, !invocation.files.isEmpty {
            NSApp.setActivationPolicy(.accessory)
            dispatchAction(action, files: invocation.files, returnToControlCenter: false)
        } else {
            NSApp.setActivationPolicy(.regular)
            // Ensure Finder Quick Actions are registered on first launch
            let statuses = QuickActionInstaller.installedStatus()
            if statuses.values.contains(false) {
                _ = try? QuickActionInstaller.installAll()
            }
            showControlCenter()
        }
    }

    private func showControlCenter() {
        windowController.onUserClose = { [weak self] in
            self?.terminateApp()
        }
        windowController.present(title: "Tool4Everything", floating: false) {
            ControlCenterView(
                onRunActionManually: { [weak self] actionID in
                    self?.pickFilesAndRun(actionID)
                },
                onClose: { [weak self] in
                    self?.terminateApp()
                }
            )
        }
    }

    private func pickFilesAndRun(_ action: ToolActionID) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = (action == .archiveCompress)
        panel.allowsMultipleSelection = (action != .videoCrop && action != .imageMosaic)
        panel.prompt = "选择"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            dispatchAction(action, files: panel.urls, returnToControlCenter: true)
        }
    }

    // MARK: - Action Dispatcher

    private func dispatchAction(_ action: ToolActionID, files: [URL], returnToControlCenter: Bool) {
        cancellation = CancellationToken()

        switch action {
        case .archiveCompress:
            showArchiveCompressModal(files: files, returnToControlCenter: returnToControlCenter)

        case .archiveExtract:
            let targets = ArchiveEngine.normalizeArchiveTargets(files)
            runExtractionFlow(targets: targets, index: 0, extractedCount: 0, returnToControlCenter: returnToControlCenter)

        case .imageCompress:
            runProgressJob(initialTitle: "正在压缩图片…", returnToControlCenter: returnToControlCenter) { token, update in
                try await ImageCompressEngine.compressBatch(inputs: files, cancellation: token, onProgress: update)
            }

        case .imageMosaic:
            showImageMosaicModal(file: files[0], returnToControlCenter: returnToControlCenter)

        case .audioCompress:
            runProgressJob(initialTitle: "正在压缩音频…", returnToControlCenter: returnToControlCenter) { token, update in
                try await AudioCompressEngine.compressBatch(inputs: files, cancellation: token, onProgress: update)
            }

        case .videoCompress:
            runProgressJob(initialTitle: "正在压缩视频…", returnToControlCenter: returnToControlCenter) { token, update in
                try await VideoCompressEngine.compressBatch(inputs: files, cancellation: token, onProgress: update)
            }

        case .videoCrop:
            showVideoCropModal(file: files[0], returnToControlCenter: returnToControlCenter)
        }
    }

    // MARK: - 1. Archive Compress Modal -> Progress

    private func showArchiveCompressModal(files: [URL], returnToControlCenter: Bool) {
        let summary = files.count == 1 ? files[0].lastPathComponent : "\(files.count) 个项目"
        windowController.onUserClose = { [weak self] in
            self?.finishFlow(returnToControlCenter: returnToControlCenter)
        }
        windowController.present(title: "压缩打包") {
            ArchiveCompressView(
                itemSummary: summary,
                onConfirm: { [weak self] options in
                    guard let self else { return }
                    self.runProgressJob(initialTitle: "正在压缩打包…", returnToControlCenter: returnToControlCenter) { token, update in
                        let out = try await ArchiveEngine.compress(
                            inputs: files,
                            options: options,
                            cancellation: token,
                            onProgress: update
                        )
                        return "已生成 \(out.lastPathComponent)"
                    }
                },
                onCancel: { [weak self] in
                    self?.finishFlow(returnToControlCenter: returnToControlCenter)
                }
            )
        }
    }

    // MARK: - 2. Archive Extract (Zero-Dialog unless Encrypted)

    private func runExtractionFlow(
        targets: [URL],
        index: Int,
        extractedCount: Int,
        cachedPassword: String? = nil,
        passwordError: String? = nil,
        returnToControlCenter: Bool
    ) {
        guard index < targets.count else {
            finishFlow(returnToControlCenter: returnToControlCenter)
            return
        }

        let target = targets[index]

        if passwordError != nil {
            promptArchivePassword(
                target: target,
                errorText: passwordError,
                targets: targets,
                index: index,
                extractedCount: extractedCount,
                returnToControlCenter: returnToControlCenter
            )
            return
        }

        Task {
            if cachedPassword == nil {
                let needsPW = await ArchiveEngine.checkNeedsPassword(target)
                if needsPW {
                    promptArchivePassword(
                        target: target,
                        errorText: nil,
                        targets: targets,
                        index: index,
                        extractedCount: extractedCount,
                        returnToControlCenter: returnToControlCenter
                    )
                    return
                }
            }

            executeSingleExtraction(
                target: target,
                password: cachedPassword,
                targets: targets,
                index: index,
                extractedCount: extractedCount,
                returnToControlCenter: returnToControlCenter
            )
        }
    }

    private func promptArchivePassword(
        target: URL,
        errorText: String?,
        targets: [URL],
        index: Int,
        extractedCount: Int,
        returnToControlCenter: Bool
    ) {
        windowController.onUserClose = { [weak self] in
            self?.finishFlow(returnToControlCenter: returnToControlCenter)
        }
        windowController.present(title: "解压密码") {
            PasswordPromptView(
                archiveName: target.lastPathComponent,
                errorMessage: errorText,
                onConfirm: { [weak self] pw in
                    self?.executeSingleExtraction(
                        target: target,
                        password: pw,
                        targets: targets,
                        index: index,
                        extractedCount: extractedCount,
                        returnToControlCenter: returnToControlCenter
                    )
                },
                onCancel: { [weak self] in
                    self?.finishFlow(returnToControlCenter: returnToControlCenter)
                }
            )
        }
    }

    private func executeSingleExtraction(
        target: URL,
        password: String?,
        targets: [URL],
        index: Int,
        extractedCount: Int,
        returnToControlCenter: Bool
    ) {
        let hud = ProgressHUDModel()
        hud.message = "正在解压 \(target.lastPathComponent)…"
        let token = CancellationToken()
        self.cancellation = token

        windowController.onUserClose = { [weak self] in
            token.cancel()
            self?.finishFlow(returnToControlCenter: returnToControlCenter)
        }
        windowController.present(title: "解压进度") {
            ProgressHUDView(model: hud) { [weak self] in
                if hud.phase == .running {
                    token.cancel()
                }
                self?.finishFlow(returnToControlCenter: returnToControlCenter)
            }
        }

        Task {
            do {
                let out = try await ArchiveEngine.extract(
                    archive: target,
                    password: password,
                    cancellation: token
                ) { pct, msg in
                    Task { @MainActor in
                        hud.progress = pct
                        hud.message = msg
                    }
                }

                if index + 1 < targets.count {
                    runExtractionFlow(
                        targets: targets,
                        index: index + 1,
                        extractedCount: extractedCount + 1,
                        returnToControlCenter: returnToControlCenter
                    )
                } else {
                    hud.progress = 1.0
                    hud.phase = .succeeded
                    hud.message = targets.count == 1
                        ? "已解压至 \(out.lastPathComponent)"
                        : "已完成 \(targets.count) 个压缩包解压"
                    try? await Task.sleep(nanoseconds: 1_300_000_000)
                    finishFlow(returnToControlCenter: returnToControlCenter)
                }
            } catch ToolError.passwordRequired {
                runExtractionFlow(
                    targets: targets,
                    index: index,
                    extractedCount: extractedCount,
                    passwordError: "该压缩包已加密，请输入密码",
                    returnToControlCenter: returnToControlCenter
                )
            } catch ToolError.wrongPassword {
                runExtractionFlow(
                    targets: targets,
                    index: index,
                    extractedCount: extractedCount,
                    passwordError: "密码错误，请重新输入",
                    returnToControlCenter: returnToControlCenter
                )
            } catch ToolError.cancelled {
                finishFlow(returnToControlCenter: returnToControlCenter)
            } catch {
                hud.phase = .failed
                hud.message = error.localizedDescription
            }
        }
    }

    // MARK: - 3. Image Mosaic Interactive Modal -> Save / Overwrite

    private func showImageMosaicModal(file: URL, returnToControlCenter: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let doc = try await Task.detached(priority: .userInitiated) {
                    try MosaicDocument(url: file)
                }.value

                self.windowController.onUserClose = { [weak self] in
                    self?.finishFlow(returnToControlCenter: returnToControlCenter)
                }
                self.windowController.present(title: "图片马赛克") {
                    ImageMosaicView(
                        document: doc,
                        onSaveAction: { [weak self] document, maskGrid, saveMode in
                            guard let self else { return }
                            let label = (saveMode == .overwrite) ? "正在覆盖保存…" : "正在保存图片…"
                            self.runProgressJob(initialTitle: label, returnToControlCenter: returnToControlCenter) { token, update in
                                update(0.4, label)
                                let out = try await ImageMosaicEngine.save(
                                    document: document,
                                    maskGrid: maskGrid,
                                    mode: saveMode,
                                    cancellation: token
                                )
                                update(1.0, "完成")
                                return saveMode == .overwrite
                                    ? "已覆盖 \(out.lastPathComponent)"
                                    : "已保存 \(out.lastPathComponent)"
                            }
                        },
                        onCancel: { [weak self] in
                            self?.finishFlow(returnToControlCenter: returnToControlCenter)
                        }
                    )
                }
            } catch {
                self.showErrorHUD(error.localizedDescription, returnToControlCenter: returnToControlCenter)
            }
        }
    }

    // MARK: - 4. Video Crop Interactive Modal -> Progress

    private func showVideoCropModal(file: URL, returnToControlCenter: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let meta = try await VideoCropEngine.probeVideo(url: file)
                self.windowController.onUserClose = { [weak self] in
                    self?.finishFlow(returnToControlCenter: returnToControlCenter)
                }
                self.windowController.present(title: "视频裁切") {
                    VideoCropView(
                        metadata: meta,
                        onAction: { [weak self] rect, saveMode in
                            guard let self else { return }
                            let label = (saveMode == .overwrite) ? "正在裁切并覆盖…" : "正在裁切并导出…"
                            self.runProgressJob(initialTitle: label, returnToControlCenter: returnToControlCenter) { token, update in
                                let out = try await VideoCropEngine.cropVideo(
                                    metadata: meta,
                                    crop: rect,
                                    saveMode: saveMode,
                                    cancellation: token,
                                    onProgress: update
                                )
                                return saveMode == .overwrite
                                    ? "已覆盖 \(out.lastPathComponent) (\(rect.width)×\(rect.height))"
                                    : "已导出 \(out.lastPathComponent) (\(rect.width)×\(rect.height))"
                            }
                        },
                        onCancel: { [weak self] in
                            self?.finishFlow(returnToControlCenter: returnToControlCenter)
                        }
                    )
                }
            } catch {
                self.showErrorHUD(error.localizedDescription, returnToControlCenter: returnToControlCenter)
            }
        }
    }

    // MARK: - Generic Minimal Progress Runner

    private func runProgressJob(
        initialTitle: String,
        returnToControlCenter: Bool,
        work: @escaping @Sendable (CancellationToken, @escaping @Sendable (Double, String) -> Void) async throws -> String
    ) {
        let hud = ProgressHUDModel()
        hud.message = initialTitle
        let token = CancellationToken()
        self.cancellation = token

        windowController.onUserClose = { [weak self] in
            token.cancel()
            self?.finishFlow(returnToControlCenter: returnToControlCenter)
        }
        windowController.present(title: "处理进度") {
            ProgressHUDView(model: hud) { [weak self] in
                if hud.phase == .running {
                    token.cancel()
                }
                self?.finishFlow(returnToControlCenter: returnToControlCenter)
            }
        }

        Task {
            do {
                let summary = try await work(token) { pct, msg in
                    Task { @MainActor in
                        hud.progress = pct
                        if !msg.hasPrefix("out_time_us=") {
                            hud.message = msg
                        }
                    }
                }
                hud.progress = 1.0
                hud.phase = .succeeded
                hud.message = summary
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                finishFlow(returnToControlCenter: returnToControlCenter)
            } catch ToolError.cancelled {
                finishFlow(returnToControlCenter: returnToControlCenter)
            } catch {
                hud.phase = .failed
                hud.message = error.localizedDescription
            }
        }
    }

    private func showErrorHUD(_ message: String, returnToControlCenter: Bool) {
        let hud = ProgressHUDModel()
        hud.phase = .failed
        hud.message = message
        windowController.onUserClose = { [weak self] in
            self?.finishFlow(returnToControlCenter: returnToControlCenter)
        }
        windowController.present(title: "错误") {
            ProgressHUDView(model: hud) { [weak self] in
                self?.finishFlow(returnToControlCenter: returnToControlCenter)
            }
        }
    }

    private func finishFlow(returnToControlCenter: Bool) {
        if returnToControlCenter {
            showControlCenter()
        } else {
            terminateApp()
        }
    }

    private func terminateApp() {
        guard !isTerminating else { return }
        isTerminating = true
        windowController.onUserClose = nil
        windowController.close()
        NSApp.terminate(nil)
    }
}

@main
enum Tool4EverythingMain {
    static func main() {
        let inv = CLIInvocation.parse(CommandLine.arguments)

        if inv.installQuickActions {
            do {
                let installed = try QuickActionInstaller.installAll(explicitAppExecutablePath: inv.explicitAppBin)
                for url in installed {
                    print("Installed: \(url.path)")
                }
                exit(0)
            } catch {
                fputs("Install failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if inv.uninstallQuickActions {
            do {
                try QuickActionInstaller.uninstallAll()
                print("Uninstalled all Tool4Everything Quick Actions.")
                exit(0)
            } catch {
                fputs("Uninstall failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if inv.headless, let action = inv.action {
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var exitStatus: Int32 = 0
            Task.detached {
                do {
                    try await runHeadless(inv: inv, action: action)
                } catch {
                    fputs("Error: \(error.localizedDescription)\n", stderr)
                    exitStatus = 1
                }
                sem.signal()
            }
            sem.wait()
            exit(exitStatus)
        }

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let coordinator = AppCoordinator(invocation: inv)
            app.delegate = coordinator
            withExtendedLifetime(coordinator) {
                app.run()
            }
        }
    }

    private static func runHeadless(inv: CLIInvocation, action: ToolActionID) async throws {
        let token = CancellationToken()
        switch action {
        case .archiveCompress:
            let opts = ArchiveCompressOptions(
                format: inv.format,
                password: inv.password,
                splitSizeMB: inv.splitSizeMB
            )
            let out = try await ArchiveEngine.compress(inputs: inv.files, options: opts, cancellation: token) { _, _ in }
            print(out.path)

        case .archiveExtract:
            for target in ArchiveEngine.normalizeArchiveTargets(inv.files) {
                let out = try await ArchiveEngine.extract(
                    archive: target,
                    password: inv.password.isEmpty ? nil : inv.password,
                    cancellation: token
                ) { _, _ in }
                print(out.path)
            }

        case .imageCompress:
            let summary = try await ImageCompressEngine.compressBatch(inputs: inv.files, cancellation: token) { _, _ in }
            print(summary)

        case .imageMosaic:
            guard let first = inv.files.first else {
                throw ToolError.invalidInput("缺少图片输入")
            }
            let doc = try MosaicDocument(url: first)
            var grid = [Bool](repeating: false, count: doc.gridCols * doc.gridRows)
            let rect: CGRect
            if let spec = inv.cropSpec {
                rect = CGRect(x: spec.x, y: spec.y, width: spec.width, height: spec.height)
            } else {
                rect = CGRect(
                    x: doc.pixelWidth / 4,
                    y: doc.pixelHeight / 4,
                    width: doc.pixelWidth / 2,
                    height: doc.pixelHeight / 2
                )
            }
            doc.paintRect(rect, into: &grid)
            let mode: ImageMosaicSaveMode = (inv.cropSaveMode == .overwrite) ? .overwrite : .saveSameDirectory
            let out = try await ImageMosaicEngine.save(document: doc, maskGrid: grid, mode: mode, cancellation: token)
            print(out.path)

        case .audioCompress:
            let summary = try await AudioCompressEngine.compressBatch(inputs: inv.files, cancellation: token) { _, _ in }
            print(summary)

        case .videoCompress:
            let summary = try await VideoCompressEngine.compressBatch(inputs: inv.files, cancellation: token) { _, _ in }
            print(summary)

        case .videoCrop:
            guard let first = inv.files.first else {
                throw ToolError.invalidInput("缺少视频输入")
            }
            let meta = try await VideoCropEngine.probeVideo(url: first)
            let rect = inv.cropSpec ?? PixelCropRect(
                x: meta.displayWidth / 10,
                y: meta.displayHeight / 10,
                width: meta.displayWidth * 4 / 5,
                height: meta.displayHeight * 4 / 5
            )
            let out = try await VideoCropEngine.cropVideo(
                metadata: meta,
                crop: rect,
                saveMode: inv.cropSaveMode,
                cancellation: token
            ) { _, _ in }
            print(out.path)
        }
    }
}
