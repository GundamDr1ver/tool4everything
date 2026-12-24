import SwiftUI
import AppKit
import CoreGraphics

@MainActor
final class ImageMosaicViewModel: ObservableObject {
    let document: MosaicDocument

    @Published var renderedCGImage: CGImage
    @Published var zoom: CGFloat = 1.0
    @Published var panOffset: CGPoint = .zero
    @Published var isMosaicActive: Bool = false
    @Published private(set) var hasEdits: Bool = false
    @Published private(set) var canUndo: Bool = false

    private(set) var maskGrid: [Bool]
    private var undoStack: [[Bool]] = []
    private var strokeSnapshotBeforeDrag: [Bool]?

    static let minZoom: CGFloat = 0.25
    static let maxZoom: CGFloat = 12.0
    static let zoomStep: CGFloat = 1.25

    /// Screen brush radius in logical points; zooming in automatically yields finer image-space precision.
    static let screenBrushRadiusPt: CGFloat = 15.0

    init(document: MosaicDocument) {
        self.document = document
        self.renderedCGImage = document.originalCGImage
        self.maskGrid = [Bool](repeating: false, count: document.gridCols * document.gridRows)
    }

    /// Computes CSS `object-fit: scale-down` base display size in logical points (`min(1.0, containScale)`).
    func baseDisplaySize(in viewport: CGSize) -> CGSize {
        let iw = CGFloat(max(1, document.pixelWidth))
        let ih = CGFloat(max(1, document.pixelHeight))
        let fitScale = min(viewport.width / iw, viewport.height / ih)
        let scaleDown = min(1.0, fitScale)
        return CGSize(width: iw * scaleDown, height: ih * scaleDown)
    }

    func currentDisplaySize(in viewport: CGSize) -> CGSize {
        let base = baseDisplaySize(in: viewport)
        return CGSize(width: base.width * zoom, height: base.height * zoom)
    }

    func clampedPan(_ candidate: CGPoint, in viewport: CGSize, forZoom z: CGFloat? = nil) -> CGPoint {
        let base = baseDisplaySize(in: viewport)
        let targetZoom = z ?? zoom
        let dispW = base.width * targetZoom
        let dispH = base.height * targetZoom

        let maxX = max(0, (dispW - viewport.width) / 2.0)
        let maxY = max(0, (dispH - viewport.height) / 2.0)

        return CGPoint(
            x: min(maxX, max(-maxX, candidate.x)),
            y: min(maxY, max(-maxY, candidate.y))
        )
    }

    func zoomIn(viewport: CGSize) {
        applyZoom(min(Self.maxZoom, zoom * Self.zoomStep), viewport: viewport)
    }

    func zoomOut(viewport: CGSize) {
        applyZoom(max(Self.minZoom, zoom / Self.zoomStep), viewport: viewport)
    }

    func resetZoom() {
        zoom = 1.0
        panOffset = .zero
    }

    private func applyZoom(_ newZoom: CGFloat, viewport: CGSize) {
        let snapped: CGFloat = abs(newZoom - 1.0) < 0.03 ? 1.0 : newZoom
        let ratio = snapped / max(0.01, zoom)
        let scaledPan = CGPoint(x: panOffset.x * ratio, y: panOffset.y * ratio)
        zoom = snapped
        panOffset = clampedPan(scaledPan, in: viewport, forZoom: snapped)
    }

    func scrollBy(dx: CGFloat, dy: CGFloat, viewport: CGSize) {
        let next = CGPoint(x: panOffset.x + dx, y: panOffset.y + dy)
        panOffset = clampedPan(next, in: viewport)
    }

    // MARK: - Painting & Undo

    func beginStroke() {
        strokeSnapshotBeforeDrag = maskGrid
    }

    func paintStrokeSegment(from p0: CGPoint, to p1: CGPoint, viewport: CGSize) {
        let disp = currentDisplaySize(in: viewport)
        let pxPerPt = CGFloat(document.pixelWidth) / max(1.0, disp.width)
        let radiusPx = Self.screenBrushRadiusPt * pxPerPt

        if document.paintSegment(from: p0, to: p1, radiusPx: radiusPx, into: &maskGrid) {
            renderedCGImage = document.renderCompositeCGImage(maskGrid: maskGrid)
            hasEdits = maskGrid.contains(true)
        }
    }

    func endStroke() {
        if let before = strokeSnapshotBeforeDrag, before != maskGrid {
            undoStack.append(before)
            if undoStack.count > 40 {
                undoStack.removeFirst()
            }
            canUndo = !undoStack.isEmpty
            hasEdits = maskGrid.contains(true)
        }
        strokeSnapshotBeforeDrag = nil
    }

    func undo() {
        guard let last = undoStack.popLast() else { return }
        maskGrid = last
        renderedCGImage = document.renderCompositeCGImage(maskGrid: maskGrid)
        canUndo = !undoStack.isEmpty
        hasEdits = maskGrid.contains(true)
    }
}

// MARK: - Native AppKit Interactive Canvas (Scroll Wheel, Shift+Wheel, Live Mosaic Brush)

struct MosaicInteractiveCanvas: NSViewRepresentable {
    @ObservedObject var model: ImageMosaicViewModel
    let viewportSize: CGSize

    func makeNSView(context: Context) -> MosaicCanvasNSView {
        let v = MosaicCanvasNSView()
        v.model = model
        v.viewportSize = viewportSize
        return v
    }

    func updateNSView(_ nsView: MosaicCanvasNSView, context: Context) {
        nsView.model = model
        nsView.viewportSize = viewportSize
        nsView.needsDisplay = true
    }
}

final class MosaicCanvasNSView: NSView {
    weak var model: ImageMosaicViewModel?
    var viewportSize: CGSize = .zero

    private var trackingArea: NSTrackingArea?
    private var hoverPointInView: CGPoint?
    private var lastPaintedImagePixelPoint: CGPoint?
    private var lastPanMousePoint: CGPoint?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        self.trackingArea = area
    }

    private func imageDrawRect() -> CGRect {
        guard let model else { return .zero }
        let vp = bounds.size.width > 1 ? bounds.size : viewportSize
        let disp = model.currentDisplaySize(in: vp)
        let originX = (vp.width - disp.width) / 2.0 + model.panOffset.x
        let originY = (vp.height - disp.height) / 2.0 + model.panOffset.y
        return CGRect(x: originX, y: originY, width: disp.width, height: disp.height)
    }

    private func viewPointToImagePixel(_ pt: CGPoint, drawRect: CGRect) -> CGPoint? {
        guard let model, drawRect.width > 0.5, drawRect.height > 0.5 else { return nil }
        let normX = (pt.x - drawRect.minX) / drawRect.width
        let normY = (pt.y - drawRect.minY) / drawRect.height
        return CGPoint(
            x: normX * CGFloat(model.document.pixelWidth),
            y: normY * CGFloat(model.document.pixelHeight)
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let model else { return }

        ctx.saveGState()
        ctx.clip(to: bounds)

        let drawRect = imageDrawRect()
        let cgImg = model.renderedCGImage

        // Draw subtle checkerboard behind images with alpha
        drawCheckerboardIfTransparent(in: drawRect, context: ctx)

        // CoreGraphics draw(_:in:) in a flipped NSView flips vertically unless translated/scaled locally
        ctx.saveGState()
        ctx.interpolationQuality = model.zoom >= 2.0 ? .none : .high
        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.draw(cgImg, in: CGRect(x: 0, y: 0, width: drawRect.width, height: drawRect.height))
        ctx.restoreGState()

        // Draw crisp brush cursor ring when Mosaic painting mode is active
        if model.isMosaicActive,
           let hover = hoverPointInView,
           drawRect.insetBy(dx: -20, dy: -20).contains(hover) {
            let r = ImageMosaicViewModel.screenBrushRadiusPt
            let ringRect = CGRect(x: hover.x - r, y: hover.y - r, width: r * 2, height: r * 2)

            ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.55).cgColor)
            ctx.setLineWidth(2.2)
            ctx.strokeEllipse(in: ringRect)

            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(1.2)
            ctx.strokeEllipse(in: ringRect)
        }

        ctx.restoreGState()
    }

    private func drawCheckerboardIfTransparent(in rect: CGRect, context: CGContext) {
        let visible = rect.intersection(bounds)
        guard !visible.isNull, !visible.isEmpty else { return }
        context.saveGState()
        context.clip(to: visible)
        context.setFillColor(NSColor.white.withAlphaComponent(0.04).cgColor)
        context.fill(visible)
        context.restoreGState()
    }

    // MARK: - Scroll Wheel & Shift + Scroll Wheel Panning

    override func scrollWheel(with event: NSEvent) {
        guard let model else { return }
        let vp = bounds.size.width > 1 ? bounds.size : viewportSize

        var dx = event.scrollingDeltaX
        var dy = event.scrollingDeltaY

        // Support Shift + vertical wheel -> horizontal left/right movement across all mice & drivers
        if event.modifierFlags.contains(.shift) && abs(dx) < 0.001 && abs(dy) > 0.001 {
            dx = dy
            dy = 0
        }

        // Discrete notched mouse wheels emit line-based deltas; scale for smooth responsive travel
        if !event.hasPreciseScrollingDeltas {
            dx *= 14.0
            dy *= 14.0
        }

        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            model.scrollBy(dx: dx, dy: dy, viewport: vp)
            needsDisplay = true
        }
    }

    // MARK: - Mouse Painting & Browsing

    override func mouseMoved(with event: NSEvent) {
        hoverPointInView = convert(event.locationInWindow, from: nil)
        updateCursor()
        if model?.isMosaicActive == true {
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) {
        hoverPointInView = convert(event.locationInWindow, from: nil)
        updateCursor()
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hoverPointInView = nil
        NSCursor.arrow.set()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let model else { return }
        let pt = convert(event.locationInWindow, from: nil)
        hoverPointInView = pt
        let vp = bounds.size.width > 1 ? bounds.size : viewportSize

        if model.isMosaicActive {
            let rect = imageDrawRect()
            guard let imgPt = viewPointToImagePixel(pt, drawRect: rect) else { return }
            model.beginStroke()
            lastPaintedImagePixelPoint = imgPt
            model.paintStrokeSegment(from: imgPt, to: imgPt, viewport: vp)
            needsDisplay = true
        } else {
            lastPanMousePoint = pt
            updateCursor(draggingPan: true)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let model else { return }
        let pt = convert(event.locationInWindow, from: nil)
        hoverPointInView = pt
        let vp = bounds.size.width > 1 ? bounds.size : viewportSize

        if model.isMosaicActive {
            let rect = imageDrawRect()
            guard let imgPt = viewPointToImagePixel(pt, drawRect: rect) else { return }
            let prev = lastPaintedImagePixelPoint ?? imgPt
            model.paintStrokeSegment(from: prev, to: imgPt, viewport: vp)
            lastPaintedImagePixelPoint = imgPt
            needsDisplay = true
        } else if let prevPan = lastPanMousePoint {
            let dx = pt.x - prevPan.x
            let dy = pt.y - prevPan.y
            lastPanMousePoint = pt
            model.scrollBy(dx: dx, dy: dy, viewport: vp)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let model else { return }
        if model.isMosaicActive {
            model.endStroke()
            lastPaintedImagePixelPoint = nil
        } else {
            lastPanMousePoint = nil
            updateCursor(draggingPan: false)
        }
        needsDisplay = true
    }

    private func updateCursor(draggingPan: Bool = false) {
        guard let model else {
            NSCursor.arrow.set()
            return
        }
        if model.isMosaicActive {
            NSCursor.crosshair.set()
        } else {
            let vp = bounds.size.width > 1 ? bounds.size : viewportSize
            let disp = model.currentDisplaySize(in: vp)
            let canPan = disp.width > vp.width + 1 || disp.height > vp.height + 1
            if canPan {
                (draggingPan ? NSCursor.closedHand : NSCursor.openHand).set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }
}

// MARK: - Main SwiftUI Window View

struct ImageMosaicView: View {
    @StateObject private var model: ImageMosaicViewModel
    let viewportSize: CGSize
    let onSaveAction: (MosaicDocument, [Bool], ImageMosaicSaveMode) -> Void
    let onCancel: () -> Void

    init(
        document: MosaicDocument,
        onSaveAction: @escaping (MosaicDocument, [Bool], ImageMosaicSaveMode) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _model = StateObject(wrappedValue: ImageMosaicViewModel(document: document))
        self.viewportSize = Self.computeScreenProportionalViewport()
        self.onSaveAction = onSaveAction
        self.onCancel = onCancel
    }

    /// Computes viewport size from active screen's physical pixel dimensions & backingScaleFactor,
    /// maintaining a consistent screen proportion (~56% width × ~62% height) across HiDPI & standard displays.
    static func computeScreenProportionalViewport() -> CGSize {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen else {
            return CGSize(width: 780, height: 520)
        }

        let scale = max(1.0, screen.backingScaleFactor)
        let screenPixelW = screen.frame.width * scale
        let screenPixelH = screen.frame.height * scale

        let targetPtW = (screenPixelW * 0.56) / scale
        let targetPtH = (screenPixelH * 0.60) / scale

        let chromeW = UIMetrics.windowPadding * 2
        let chromeH = UIMetrics.windowPadding * 2 + 40 // bottom bar + spacing
        let maxAllowedW = max(360, screen.visibleFrame.width - chromeW - 32)
        let maxAllowedH = max(260, screen.visibleFrame.height - chromeH - 32)

        return CGSize(
            width: min(maxAllowedW, max(420, targetPtW.rounded())),
            height: min(maxAllowedH, max(300, targetPtH.rounded()))
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MosaicInteractiveCanvas(model: model, viewportSize: viewportSize)
                .frame(width: viewportSize.width, height: viewportSize.height)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.09), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            HStack(spacing: 10) {
                // Three side-by-side zoom buttons: '-' , '1' , '+'
                HStack(spacing: 1) {
                    zoomGroupButton(label: "-") {
                        model.zoomOut(viewport: viewportSize)
                    }
                    Divider()
                        .frame(height: 14)
                    zoomGroupButton(label: "1") {
                        model.resetZoom()
                    }
                    Divider()
                        .frame(height: 14)
                    zoomGroupButton(label: "+") {
                        model.zoomIn(viewport: viewportSize)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                )

                Text("\(Int((model.zoom * 100).rounded()))%")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 40, alignment: .leading)

                // Mosaic brush toggle button
                Button {
                    model.isMosaicActive.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "checkerboard.rectangle")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("马赛克")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(model.isMosaicActive ? Color.white : Color.primary)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(model.isMosaicActive ? Color.accentColor : Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                model.isMosaicActive ? Color.clear : Color.primary.opacity(0.10),
                                lineWidth: 0.75
                            )
                    )
                }
                .buttonStyle(.plain)

                if model.canUndo {
                    Button {
                        model.undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .medium))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .keyboardShortcut("z", modifiers: [.command])
                    .help("撤回上一笔 (⌘Z)")
                }

                Spacer(minLength: 0)

                Button("取消") {
                    onCancel()
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                Button("覆盖") {
                    onSaveAction(model.document, model.maskGrid, .overwrite)
                }
                .controlSize(.small)
                .disabled(!model.hasEdits)

                Button("保存") {
                    onSaveAction(model.document, model.maskGrid, .saveSameDirectory)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.hasEdits)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: viewportSize.width)
        .padding(UIMetrics.windowPadding)
        .fixedSize(horizontal: true, vertical: true)
    }

    @ViewBuilder
    private func zoomGroupButton(label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .frame(width: 28, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
