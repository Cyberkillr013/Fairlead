import SwiftUI
import AppKit

/// The frosted sheet behind the whole window: the desktop, blurred, plus the theme's tint.
struct FrostedBackdrop: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var plain

    var body: some View {
        BehindWindowBlur()
            .overlay(Style.shared.tint.opacity(plain || contrast == .increased ? 1 : Style.shared.choice.windowTint))
            .clipShape(.rect(cornerRadius: Metrics.windowRadius))
    }
}

private struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        // Behind-window blur ignores layer clipping, so round it with a mask.
        let r = Metrics.windowRadius
        let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        mask.resizingMode = .stretch
        view.maskImage = mask
        return view
    }
    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

extension Color {
    /// Green and orange that stay readable as text on light backgrounds.
    static let good = readable(light: (0.08, 0.42, 0.24), dark: (0.45, 0.86, 0.58))
    static let caution = readable(light: (0.62, 0.32, 0.0), dark: (1.0, 0.72, 0.32))

    private static func readable(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }

    /// "#rrggbb", or `nil` for anything else.
    init?(hex: String) {
        guard hex.count == 7, hex.first == "#", let rgb = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(rgb >> 16 & 0xFF) / 255, green: Double(rgb >> 8 & 0xFF) / 255, blue: Double(rgb & 0xFF) / 255)
    }

    /// The raised pill behind the active tab.
    static let raised = Color(nsColor: NSColor(name: nil) { appearance in
        NSColor(white: 1, alpha: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.2 : 0.8)
    })
}

enum Metrics {
    static let windowRadius: CGFloat = 26
    static let panelRadius: CGFloat = 18
    static let gap: CGFloat = 8
}

extension View {
    /// Frosted glass for the sidebar, toolbar and tab strips.
    func controlGlass(_ shape: some Shape = .capsule) -> some View {
        // Behind the content rather than around it, so text keeps the normal
        // light and dark colours instead of the glass's own.
        background { Color.clear.glassEffect(.regular, in: shape) }
    }
}

/// Makes the hosting window see-through so the backdrop can blur the desktop.
struct TransparentWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.minSize = NSSize(width: 860, height: 560)
            window.tabbingMode = .disallowed
            placeButtons()
            // AppKit moves the buttons back whenever it lays out the title bar. Watching
            // the button itself puts it right before the next frame, so nothing jumps.
            if let close = window.standardWindowButton(.closeButton) {
                close.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(placeButtons), name: NSView.frameDidChangeNotification, object: close)
            }
            for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didExitFullScreenNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(placeButtons), name: name, object: window)
            }
            for name in [NSWindow.didUpdateNotification, NSWindow.didBecomeKeyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(freeKeyboard), name: name, object: window)
            }
        }

        /// macOS gives the keyboard to the first text field when a window appears and again
        /// when it first becomes active. Nobody asked for that, and a session wouldn't get
        /// it then. Once for each, so that a field the user chooses keeps it.
        @objc private func freeKeyboard(_ note: Notification) {
            guard let window, window.isVisible else { return }
            NotificationCenter.default.removeObserver(self, name: note.name, object: window)
            if window.firstResponder is NSText { window.makeFirstResponder(nil) }
        }

        /// Moves the close, minimise and zoom buttons clear of the panel's rounded
        /// corner.
        @objc private func placeButtons() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                guard let button = window.standardWindowButton(kind), let bar = button.superview else { continue }
                let fromTop = 27 - button.frame.height / 2
                let origin = NSPoint(x: 22 + CGFloat(i) * 21, y: bar.isFlipped ? fromTop : bar.bounds.height - fromTop - button.frame.height)
                // Only when needed: moving the close button calls this method again.
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
