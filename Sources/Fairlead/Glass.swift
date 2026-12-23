import SwiftUI
import AppKit

/// How much colour is laid into the glass. 0 is Apple's clear glass untouched.
enum GlassTint {
    static let key = "glassTint"
    static let standard = 0.3
}

/// The pane of glass the whole window is made of. The window itself is
/// transparent, so this shows whatever is behind the window.
struct WindowGlass: NSViewRepresentable {
    let tint: Double

    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        view.style = .clear
        view.cornerRadius = Metrics.windowRadius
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
    static let windowRadius: CGFloat = 26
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
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.minSize = NSSize(width: 860, height: 560)
            window.tabbingMode = .disallowed
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
