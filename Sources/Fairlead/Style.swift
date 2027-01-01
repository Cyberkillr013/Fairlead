import SwiftUI
import AppKit
import FairleadKit

/// How the app looks right now, and the way to change it. Views that read a colour or
/// font from here are drawn again when it changes.
@MainActor @Observable
final class Style {
    static let shared = Style()

    private(set) var choice: StyleChoice
    /// The user's own themes. The built-in ones are in `Theme.builtIn`.
    private(set) var ownThemes: [Theme] = []
    /// Theme files that can't be read.
    private(set) var unreadable: [String] = []
    /// Set by the main window, which knows what "System" means at the moment.
    var isDark = true
    private(set) var light: Look
    private(set) var dark: Look

    // Kept, because a new colour each time would make every view that uses it draw again.
    private(set) var accent = Color.clear
    private(set) var button = Color.clear
    private(set) var tint = Color.clear

    @ObservationIgnored private let store: UserDefaults
    @ObservationIgnored private let files: ThemeStore

    private init() {
        var store = UserDefaults.standard
        #if DEBUG
        // Snapshots must leave the user's preferences and themes alone.
        if DebugSnapshot.isRequested { store = UserDefaults(suiteName: DebugSnapshot.file + ".preferences") ?? store }
        #endif
        self.store = store
        files = ThemeStore(folder: Launch.folder.appending(path: "themes"))
        choice = StyleChoice(from: store)
        light = Look(theme: .fairlead, dark: false)
        dark = Look(theme: .fairlead, dark: true)
        (ownThemes, unreadable) = files.load()
        refresh()
    }

    var look: Look { isDark ? dark : light }
    var terminal: TerminalPalette { look.terminal }
    var themes: [Theme] { Theme.builtIn + ownThemes }
    /// The chosen theme, or the standard one if its file is gone.
    var theme: Theme { themes.first { $0.id == choice.theme } ?? .fairlead }

    private func refresh() {
        let theme = theme
        light = Look(theme: theme, accent: choice.accent, palette: choice.palette, dark: false)
        dark = Look(theme: theme, accent: choice.accent, palette: choice.palette, dark: true)
        func color(_ part: KeyPath<Look, RGB>) -> Color { Color(nsColor: .following(light: light[keyPath: part], dark: dark[keyPath: part])) }
        (accent, button, tint) = (color(\.accent), color(\.button), color(\.tint))
    }

    // MARK: Changing it

    private enum Step { case style(StyleChoice), folder(String, color: String?) }
    private var past: [Step] = []
    @ObservationIgnored private var last: (what: String, when: ContinuousClock.Instant)?

    var canUndo: Bool { !past.isEmpty }

    /// - Parameter what: names something that changes many times in a row, such as a slider. That is one step to undo.
    func change(_ what: String? = nil, _ edit: (inout StyleChoice) -> Void) {
        var new = choice
        edit(&new)
        guard new != choice else { return }
        let now = ContinuousClock.now
        if what == nil || last?.what != what || last.map({ $0.when.duration(to: now) > .seconds(1) }) != false { remember(.style(choice)) }
        last = what.map { ($0, now) }
        use(new)
    }

    private func use(_ new: StyleChoice) {
        choice = new
        choice.save(to: store)
        refresh()
    }

    private func remember(_ step: Step) { past = (past + [step]).suffix(50) }

    func binding<Value>(_ part: WritableKeyPath<StyleChoice, Value>, _ what: String? = nil) -> Binding<Value> {
        Binding(get: { self.choice[keyPath: part] }, set: { value in self.change(what) { $0[keyPath: part] = value } })
    }

    func setColor(_ color: RGB?, of folder: String, in model: AppModel) {
        guard let item = model.library[folder] else { return }
        let before = item.own[.tabColor]
        guard before.flatMap(RGB.init(hex:)) != color else { return }
        guard model.attempt("Couldn't change the color", { try model.library.set(.tabColor, to: color?.hex, for: folder) }) else { return }
        last = nil
        remember(.folder(folder, color: before))
    }

    func undo(in model: AppModel) {
        last = nil
        switch past.popLast() {
        case .style(let old): use(old)
        // The folder may be gone by now.
        case .folder(let id, let color): if model.library[id] != nil { model.attempt("Couldn't undo") { try model.library.set(.tabColor, to: color, for: id) } }
        case nil: break
        }
    }

    // MARK: The user's own themes

    func saveTheme(named name: String) throws {
        let new = choice.asTheme(named: name, from: theme)
        try files.save(new)
        reload()
        change { $0.pick(new) }
    }

    func rename(_ theme: Theme, to name: String) throws {
        var theme = theme
        theme.name = name
        try files.save(theme)
        reload()
    }

    func importTheme(_ file: URL) throws {
        let new = try ThemeStore.open(file)
        try files.save(new)
        reload()
        change { $0.pick(new) }
    }

    func delete(_ theme: Theme) throws {
        try files.delete(theme.id)
        reload()
        if choice.theme == theme.id { change { $0.pick(.fairlead) } }
    }

    private func reload() { (ownThemes, unreadable) = files.load(); refresh() }
}

// MARK: Colours

extension NSColor {
    convenience init(_ color: RGB) {
        self.init(srgbRed: CGFloat(color.red) / 255, green: CGFloat(color.green) / 255, blue: CGFloat(color.blue) / 255, alpha: 1)
    }

    /// One colour for light and one for dark windows.
    static func following(light: RGB, dark: RGB) -> NSColor {
        NSColor(name: nil) { NSColor($0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light) }
    }
}

extension Color {
    init(_ color: RGB) { self.init(nsColor: NSColor(color)) }

    /// Dark enough behind white button text in both appearances.
    @MainActor static var accentFill: Color { Style.shared.button }
    @MainActor static var accentTeal: Color { Style.shared.accent }

    /// For questions about passwords and trust. No theme changes these, so a theme can't make
    /// a warning look harmless.
    static let trustFill = Color(RGB(0x0D6B82))
    static let trustAccent = Color(nsColor: .following(light: RGB(0x0A596B), dark: RGB(0x87D9E8)))
}

// MARK: Fonts

extension AppFont {
    var design: Font.Design { switch self { case .system: .default; case .rounded: .rounded; case .serif: .serif; case .mono: .monospaced } }
    var systemDesign: NSFontDescriptor.SystemDesign { switch self { case .system: .default; case .rounded: .rounded; case .serif: .serif; case .mono: .monospaced } }
}

extension Font {
    /// A text style of the main window, in the size the user chose.
    @MainActor static func app(_ style: Font.TextStyle) -> Font {
        let size = Style.shared.choice.textSize
        if size == .standard { return .system(style) }
        let points: Double = switch style { case .caption: 10; case .callout: 12; case .title3: 15; default: 13 }
        return .system(size: (points * size.scale).rounded(), weight: style == .headline ? .bold : .regular)
    }
}

extension NSFont {
    /// The same for AppKit views.
    @MainActor static func app(weight: NSFont.Weight) -> NSFont {
        let choice = Style.shared.choice, font = NSFont.systemFont(ofSize: choice.textSize.points, weight: weight)
        return font.fontDescriptor.withDesign(choice.appFont.systemDesign).flatMap { NSFont(descriptor: $0, size: choice.textSize.points) } ?? font
    }

    /// The terminal's font. One that isn't installed any more becomes SF Mono.
    @MainActor static var terminal: NSFont {
        let choice = Style.shared.choice, size = CGFloat(choice.terminalFontSize)
        guard !choice.terminalFont.isEmpty, let font = NSFont(name: choice.terminalFont, size: size), font.isFixedPitch else { return .monospacedSystemFont(ofSize: size, weight: .regular) }
        return font
    }

    struct Choice: Identifiable, Hashable { let id: String, title: String }

    /// Fixed-width fonts for the terminal, one for each family, without those that have no letters.
    @MainActor static let terminalChoices: [Choice] = NSFontManager.shared.availableFontFamilies.compactMap { family in
        guard let font = NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family]), size: 13), font.isFixedPitch, font.familyName == family, !family.hasPrefix("."),
              "azAZ09|_~".unicodeScalars.allSatisfy(font.coveredCharacterSet.contains) else { return nil }
        return Choice(id: font.fontName, title: family)
    }
}

extension View {
    /// The user's font and size, for the main window but not for dialogs.
    @MainActor func appFont() -> some View {
        let choice = Style.shared.choice
        return font(choice.textSize == .standard ? nil : .app(.body)).fontDesign(choice.appFont.design)
    }

    /// Back to macOS's own font, for a question about passwords that lies over the window.
    func systemFont() -> some View { font(nil).fontDesign(.default) }
}
