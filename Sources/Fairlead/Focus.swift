import AppKit

extension NSWindow {
    /// Gives a session the keyboard only if nothing else is using it. A text field, a
    /// sheet or another session keeps it until the user clicks.
    func takeFocusIfFree(for view: NSView) {
        guard attachedSheet == nil else { return }
        let current = firstResponder
        if current == nil || current === self || current === view || (current as? NSView)?.window !== self { makeFirstResponder(view) }
    }
}
