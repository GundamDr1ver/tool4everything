import SwiftUI
import AVFoundation
import AppKit

@MainActor
final class VideoFramePreviewModel: ObservableObject {
    @Published var currentFrame: NSImage?
    @Published var scrubSeconds: Double = 0

    let metadata: VideoMetadata
    private let generator: AVAssetImageGenerator
    private var scrubTask: Task<Void, Never>?

    init(metadata: VideoMetadata) {
        self.metadata = metadata
        let asset = AVURLAsset(url: metadata.url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.05, preferredTimescale: 600)
        gen.maximumSize = CGSize(width: 1440, height: 1440)
        self.generator = gen

        let initialTime = min(max(0.0, metadata.durationSeconds * 0.1), 1.0)
        self.scrubSeconds = initialTime
        requestFrame(at: initialTime)
    }

    func updateScrub(_ seconds: Double) {
        scrubSeconds = seconds
        scrubTask?.cancel()
        let gen = self.generator
        scrubTask = Task {
            try? await Task.sleep(nanoseconds: 25_000_000)
            if Task.isCancelled { return }
            let cmTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            if let cgImage = try? await generateCGImage(generator: gen, time: cmTime) {
                if !Task.isCancelled {
                    self.currentFrame = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                }
            }
        }
    }

    private func requestFrame(at seconds: Double) {
        let gen = self.generator
        Task {
            let t = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
            if let cg = try? await generateCGImage(generator: gen, time: t) {
                self.currentFrame = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            } else if let cg0 = try? await generateCGImage(generator: gen, time: .zero) {
                self.currentFrame = NSImage(cgImage: cg0, size: NSSize(width: cg0.width, height: cg0.height))
            }
        }
    }
}

private func generateCGImage(generator: AVAssetImageGenerator, time: CMTime) async throws -> CGImage {
    try await withCheckedThrowingContinuation { continuation in
        generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: time)]) { _, cgImage, _, _, error in
            if let cgImage {
                continuation.resume(returning: cgImage)
            } else {
                continuation.resume(throwing: error ?? ToolError.executionFailed("无法读取视频帧"))
            }
        }
    }
}

struct VideoCropView: View {
    @StateObject private var previewModel: VideoFramePreviewModel
    let onAction: (PixelCropRect, VideoCropSaveMode) -> Void
    let onCancel: () -> Void

    // Normalized crop rect in [0, 1] x [0, 1] (top-left origin)
    @State private var cropNorm: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8)
    @State private var dragMode: DragInteraction?
    @State private var dragStartRect: CGRect = .zero

    private enum DragInteraction {
        case move
        case drawNew(origin: CGPoint)
        case resize(top: Bool, left: Bool, bottom: Bool, right: Bool)
    }

    init(
        metadata: VideoMetadata,
        onAction: @escaping (PixelCropRect, VideoCropSaveMode) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _previewModel = StateObject(wrappedValue: VideoFramePreviewModel(metadata: metadata))
        self.onAction = onAction
        self.onCancel = onCancel
    }

    private var canvasSize: CGSize {
        let maxW: CGFloat = 580
        let maxH: CGFloat = 400
        let minSide: CGFloat = 180
        let vw = CGFloat(max(1, previewModel.metadata.displayWidth))
        let vh = CGFloat(max(1, previewModel.metadata.displayHeight))
        let scale = min(maxW / vw, maxH / vh)
        let w = max(minSide, (vw * scale).rounded())
        let h = max(120, (vh * scale).rounded())
        return CGSize(width: w, height: h)
    }

    private var currentPixelCrop: PixelCropRect {
        let vw = Double(previewModel.metadata.displayWidth)
        let vh = Double(previewModel.metadata.displayHeight)
        let raw = PixelCropRect(
            x: Int((Double(cropNorm.minX) * vw).rounded()),
            y: Int((Double(cropNorm.minY) * vh).rounded()),
            width: Int((Double(cropNorm.width) * vw).rounded()),
            height: Int((Double(cropNorm.height) * vh).rounded())
        )
        return raw.clampedEven(
            maxWidth: previewModel.metadata.displayWidth,
            maxHeight: previewModel.metadata.displayHeight
        )
    }

    var body: some View {
        let cSize = canvasSize
        let px = currentPixelCrop

        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topLeading) {
                Rectangle()
                    .fill(Color.black)
                    .frame(width: cSize.width, height: cSize.height)

                if let img = previewModel.currentFrame {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: cSize.width, height: cSize.height)
                } else {
                    ProgressView()
                        .frame(width: cSize.width, height: cSize.height)
                }

                cropOverlay(in: cSize)
            }
            .frame(width: cSize.width, height: cSize.height)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
            .gesture(cropDragGesture(in: cSize))

            if previewModel.metadata.durationSeconds > 0.4 {
                HStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { previewModel.scrubSeconds },
                            set: { previewModel.updateScrub($0) }
                        ),
                        in: 0...max(0.1, previewModel.metadata.durationSeconds)
                    )
                    .controlSize(.small)
                    Text(formatTimestamp(previewModel.scrubSeconds))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }

            HStack(spacing: 8) {
                Text("\(px.width) × \(px.height) · .\(previewModel.metadata.containerExt)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)

                Spacer(minLength: 0)

                Button("取消") {
                    onCancel()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button("覆盖") {
                    onAction(currentPixelCrop, .overwrite)
                }
                .controlSize(.small)

                Button("导出") {
                    onAction(currentPixelCrop, .exportSameDirectory)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: cSize.width)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
    }

    @ViewBuilder
    private func cropOverlay(in size: CGSize) -> some View {
        let rect = CGRect(
            x: cropNorm.minX * size.width,
            y: cropNorm.minY * size.height,
            width: cropNorm.width * size.width,
            height: cropNorm.height * size.height
        )

        ZStack(alignment: .topLeading) {
            // Dimmed outside mask using even-odd fill
            Path { path in
                path.addRect(CGRect(origin: .zero, size: size))
                path.addRect(rect)
            }
            .fill(Color.black.opacity(0.52), style: FillStyle(eoFill: true))

            // Rule-of-thirds subtle grid + white selection border
            Path { path in
                path.addRect(rect)
                let thirdW = rect.width / 3.0
                let thirdH = rect.height / 3.0
                for i in 1...2 {
                    let x = rect.minX + thirdW * CGFloat(i)
                    path.move(to: CGPoint(x: x, y: rect.minY))
                    path.addLine(to: CGPoint(x: x, y: rect.maxY))
                    let y = rect.minY + thirdH * CGFloat(i)
                    path.move(to: CGPoint(x: rect.minX, y: y))
                    path.addLine(to: CGPoint(x: rect.maxX, y: y))
                }
            }
            .stroke(Color.white.opacity(0.4), lineWidth: 0.75)

            Rectangle()
                .stroke(Color.white, lineWidth: 1.6)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)

            // 8 resize handles (4 corners + 4 midpoints)
            ForEach(handlePoints(for: rect), id: \.id) { pt in
                Circle()
                    .fill(Color.white)
                    .overlay(Circle().stroke(Color.black.opacity(0.5), lineWidth: 1))
                    .frame(width: 8, height: 8)
                    .position(x: pt.point.x, y: pt.point.y)
            }
        }
        .allowsHitTesting(false)
    }

    private struct HandlePoint: Identifiable {
        let id: Int
        let point: CGPoint
    }

    private func handlePoints(for r: CGRect) -> [HandlePoint] {
        [
            HandlePoint(id: 0, point: CGPoint(x: r.minX, y: r.minY)),
            HandlePoint(id: 1, point: CGPoint(x: r.midX, y: r.minY)),
            HandlePoint(id: 2, point: CGPoint(x: r.maxX, y: r.minY)),
            HandlePoint(id: 3, point: CGPoint(x: r.maxX, y: r.midY)),
            HandlePoint(id: 4, point: CGPoint(x: r.maxX, y: r.maxY)),
            HandlePoint(id: 5, point: CGPoint(x: r.midX, y: r.maxY)),
            HandlePoint(id: 6, point: CGPoint(x: r.minX, y: r.maxY)),
            HandlePoint(id: 7, point: CGPoint(x: r.minX, y: r.midY))
        ]
    }

    private func cropDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { value in
                let minNormW = max(0.04, 16.0 / Double(max(16, previewModel.metadata.displayWidth)))
                let minNormH = max(0.04, 16.0 / Double(max(16, previewModel.metadata.displayHeight)))

                if dragMode == nil {
                    dragStartRect = cropNorm
                    dragMode = classifyHit(at: value.startLocation, in: size)
                }

                let dx = value.translation.width / size.width
                let dy = value.translation.height / size.height

                switch dragMode {
                case .move:
                    var nx = dragStartRect.minX + dx
                    var ny = dragStartRect.minY + dy
                    nx = max(0, min(1.0 - dragStartRect.width, nx))
                    ny = max(0, min(1.0 - dragStartRect.height, ny))
                    cropNorm = CGRect(x: nx, y: ny, width: dragStartRect.width, height: dragStartRect.height)

                case .drawNew(let origin):
                    let curX = max(0, min(1, value.location.x / size.width))
                    let curY = max(0, min(1, value.location.y / size.height))
                    let x0 = min(origin.x, curX)
                    let y0 = min(origin.y, curY)
                    let w = max(minNormW, min(1.0 - x0, abs(curX - origin.x)))
                    let h = max(minNormH, min(1.0 - y0, abs(curY - origin.y)))
                    cropNorm = CGRect(x: x0, y: y0, width: w, height: h)

                case .resize(let top, let left, let bottom, let right):
                    var minX = dragStartRect.minX
                    var maxX = dragStartRect.maxX
                    var minY = dragStartRect.minY
                    var maxY = dragStartRect.maxY

                    if left {
                        minX = max(0, min(maxX - minNormW, dragStartRect.minX + dx))
                    }
                    if right {
                        maxX = min(1, max(minX + minNormW, dragStartRect.maxX + dx))
                    }
                    if top {
                        minY = max(0, min(maxY - minNormH, dragStartRect.minY + dy))
                    }
                    if bottom {
                        maxY = min(1, max(minY + minNormH, dragStartRect.maxY + dy))
                    }
                    cropNorm = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

                case .none:
                    break
                }
            }
            .onEnded { _ in
                dragMode = nil
            }
    }

    private func classifyHit(at pt: CGPoint, in size: CGSize) -> DragInteraction {
        let rect = CGRect(
            x: cropNorm.minX * size.width,
            y: cropNorm.minY * size.height,
            width: cropNorm.width * size.width,
            height: cropNorm.height * size.height
        )
        let tol: CGFloat = 11

        let nearLeft = abs(pt.x - rect.minX) <= tol && pt.y >= rect.minY - tol && pt.y <= rect.maxY + tol
        let nearRight = abs(pt.x - rect.maxX) <= tol && pt.y >= rect.minY - tol && pt.y <= rect.maxY + tol
        let nearTop = abs(pt.y - rect.minY) <= tol && pt.x >= rect.minX - tol && pt.x <= rect.maxX + tol
        let nearBottom = abs(pt.y - rect.maxY) <= tol && pt.x >= rect.minX - tol && pt.x <= rect.maxX + tol

        if nearTop || nearLeft || nearBottom || nearRight {
            return .resize(top: nearTop, left: nearLeft, bottom: nearBottom, right: nearRight)
        }
        if rect.contains(pt) {
            return .move
        }
        let normOrigin = CGPoint(
            x: max(0, min(0.96, pt.x / size.width)),
            y: max(0, min(0.96, pt.y / size.height))
        )
        return .drawNew(origin: normOrigin)
    }

    private func formatTimestamp(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
