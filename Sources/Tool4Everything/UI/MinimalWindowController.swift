import AppKit
import SwiftUI

enum UIMetrics {
    /// Symmetric outer padding (top, bottom, leading, trailing) for all floating tool windows.
    static let windowPadding: CGFloat = 18
}

private final class MinimalPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class MinimalWindowController: NSObject, NSWindowDelegate {
    private(set) var window: NSPanel?
    var onUserClose: (() -> Void)?

    func present<Content: View>(
        title: String = "Tool4Everything",
        floating: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        let rootView = content()
            .ignoresSafeArea()

        let hosting = NSHostingController(rootView: rootView)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = [.intrinsicContentSize]

        if let existing = window {
            existing.title = title
            existing.contentViewController = hosting
            syncWindowSize(existing, hosting: hosting, recenter: false)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let panel = MinimalPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 120),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.titlebarSeparatorStyle = .none
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = floating
        panel.level = floating ? .floating : .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.backgroundColor = .windowBackgroundColor
        panel.delegate = self
        panel.contentViewController = hosting

        syncWindowSize(panel, hosting: hosting, recenter: true)
        self.window = panel

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func close() {
        let w = window
        window = nil
        w?.delegate = nil
        w?.orderOut(nil)
        w?.close()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        onUserClose?()
    }

    private func syncWindowSize<V: View>(_ panel: NSWindow, hosting: NSHostingController<V>, recenter: Bool) {
        hosting.view.layoutSubtreeIfNeeded()
        let fit = hosting.view.fittingSize
        guard fit.width > 10, fit.height > 10 else {
            if recenter { positionNearActiveScreenCenter(panel) }
            return
        }

        let oldFrame = panel.frame
        panel.setContentSize(fit)
        if recenter {
            positionNearActiveScreenCenter(panel)
        } else {
            // Keep top-center anchored smoothly when transitioning from modal to progress HUD
            let newX = oldFrame.midX - fit.width / 2.0
            let newY = oldFrame.maxY - fit.height
            panel.setFrameOrigin(NSPoint(x: newX.rounded(), y: newY.rounded()))
        }
    }

    private func positionNearActiveScreenCenter(_ panel: NSWindow) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let visible = screen?.visibleFrame else {
            panel.center()
            return
        }

        let size = panel.frame.size
        let verticalBias = size.height > visible.height * 0.5 ? 0.0 : visible.height * 0.06
        let x = visible.midX - size.width / 2.0
        let y = visible.midY - size.height / 2.0 + verticalBias
        let clampedX = max(visible.minX + 12, min(visible.maxX - size.width - 12, x))
        let clampedY = max(visible.minY + 12, min(visible.maxY - size.height - 12, y))
        panel.setFrameOrigin(NSPoint(x: clampedX.rounded(), y: clampedY.rounded()))
    }
}
