import AppKit

/// The line under the mouse while drawing: a click-through panel on every screen, so a drawing can cross them.
@MainActor
final class InkOverlay {
    private var panels: [NSPanel] = []

    /// Shows a line through `points`, global with a top-left origin (Core Graphics).
    func draw(_ points: [CGPoint]) {
        if panels.isEmpty { panels = NSScreen.screens.map(Self.makePanel) }
        let path = PointerCapture.inkPath(through: points)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for panel in panels {
            var toPanel = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -panel.frame.minX, ty: primaryHeight - panel.frame.minY)
            let local = path.copy(using: &toPanel)
            for case let layer as CAShapeLayer in panel.contentView?.layer?.sublayers ?? [] { layer.path = local }
        }
        CATransaction.commit()
    }

    func clear(fading: Bool) {
        let closing = panels
        panels = []
        guard fading else {
            closing.forEach { $0.orderOut(nil) }
            return
        }
        let duration = 0.35
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        for panel in closing { panel.contentView?.layer?.opacity = 0 }
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            MainActor.assumeIsolated { closing.forEach { $0.orderOut(nil) } }
        }
    }

    private static func makePanel(on screen: NSScreen) -> NSPanel {
        let panel = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        let root = CALayer()
        for stroke in PointerCapture.inkStrokes {
            let layer = CAShapeLayer()
            layer.contentsScale = screen.backingScaleFactor
            layer.fillColor = nil
            layer.strokeColor = stroke.color.cgColor
            layer.lineWidth = stroke.width
            layer.lineCap = .round
            layer.lineJoin = .round
            root.addSublayer(layer)
        }
        view.layer = root
        view.wantsLayer = true
        panel.contentView = view
        panel.orderFrontRegardless()
        return panel
    }
}
