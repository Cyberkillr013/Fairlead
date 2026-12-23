import SwiftUI
import AppKit

/// How much colour Fairlead adds to the glass. macOS already applies the tint the
/// user chose in System Settings, so by default Fairlead adds none.
enum GlassTint {
    static let key = "glassTint"
    static let standard = 0.0
}

/// A clear glass panel. The window itself is transparent and panels never sit on
/// other glass, so each one refracts what is behind the window directly.
struct GlassPanel: NSViewRepresentable {
    let tint: Double

    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        view.style = .clear
        view.cornerRadius = Metrics.panelRadius
        return view
    }

    func updateNSView(_ view: NSGlassEffectView, context: Context) {
        view.tintColor = tint > 0 ? .glassTint.withAlphaComponent(tint) : nil
    }
}

extension NSColor {
    static let glassTint = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.04, green: 0.10, blue: 0.14, alpha: 1)
            : NSColor(srgbRed: 0.93, green: 0.97, blue: 0.99, alpha: 1)
    }
}

extension Color {
    static let accentTeal = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.53, green: 0.85, blue: 0.91, alpha: 1)
            : NSColor(srgbRed: 0.04, green: 0.35, blue: 0.42, alpha: 1)
    })
}

enum Metrics {
    static let panelRadius: CGFloat = 20
    static let gap: CGFloat = 8
}

extension View {
    /// Clear, reactive glass for floating controls.
    func controlGlass(_ shape: some Shape = .capsule) -> some View {
        glassEffect(.clear.interactive(), in: shape)
    }
}

/// Makes the hosting window see-through so the glass has something to refract.
struct TransparentWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            // Without this, clicks in the see-through gaps would land in the app behind.
            window.ignoresMouseEvents = false
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.minSize = NSSize(width: 860, height: 560)
            window.tabbingMode = .disallowed
            placeButtons()
            for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didExitFullScreenNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(placeButtons), name: name, object: window)
            }
        }

        /// Moves the close, minimise and zoom buttons clear of the panel's rounded
        /// corner. AppKit puts them back on resize, hence the notifications.
        @objc private func placeButtons() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
                guard let button = window.standardWindowButton(kind), let bar = button.superview else { continue }
                let fromTop = 27 - button.frame.height / 2
                button.setFrameOrigin(NSPoint(x: 22 + CGFloat(i) * 21,
                                              y: bar.isFlipped ? fromTop : bar.bounds.height - fromTop - button.frame.height))
            }
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
