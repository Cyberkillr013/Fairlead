import Foundation

public enum Appearance: String, CaseIterable, Sendable { case system, light, dark }

/// The designs that macOS has for its own font.
public enum AppFont: String, CaseIterable, Sendable {
    case system, rounded, serif, mono
    public var title: String { switch self { case .system: "System"; case .rounded: "Rounded"; case .serif: "New York"; case .mono: "SF Mono" } }
}

public enum AppTextSize: String, CaseIterable, Sendable {
    case small, standard, large
    public var title: String { rawValue.capitalized }
    /// The size of normal text, which is 13 points on a Mac.
    public var points: Double { switch self { case .small: 12; case .standard: 13; case .large: 15 } }
    public var scale: Double { points / 13 }
}

/// Everything the user chose about how the app looks, apart from folder colours: those belong to the connections.
public struct StyleChoice: Hashable, Sendable {
    public var theme = Theme.fairlead.id
    public var appearance = Appearance.system
    /// `nil` for the theme's.
    public var accent: RGB?
    /// How much of the tint covers the frosted window, from 0 to 0.9.
    public var windowTint = 0.4
    public var appFont = AppFont.system
    public var textSize = AppTextSize.standard
    /// The id of a built-in palette, or `nil` for the theme's.
    public var palette: String?
    /// The name of a font, or "" for SF Mono.
    public var terminalFont = ""
    public var terminalFontSize = Setting.terminalFontSize.standard

    public init() {}

    @MainActor public init(from store: UserDefaults) {
        theme = Setting.theme.value(in: store)
        appearance = Setting.appearance.value(in: store)
        accent = RGB(hex: Setting.accent.value(in: store))
        windowTint = Setting.windowTint.value(in: store)
        appFont = Setting.appFont.value(in: store)
        textSize = Setting.appTextSize.value(in: store)
        palette = TerminalPalette.builtIn(Setting.terminalPalette.value(in: store))?.id
        terminalFont = Setting.terminalFont.value(in: store)
        terminalFontSize = Setting.terminalFontSize.value(in: store)
    }

    @MainActor public func save(to store: UserDefaults) {
        /// Leaves out what is as it comes, so that a later version can change what that is.
        func set<Value: Equatable>(_ key: SettingKey<Value>, _ value: Value, as stored: Any) {
            if value == key.standard { store.removeObject(forKey: key.name) } else { store.set(stored, forKey: key.name) }
        }
        set(Setting.theme, theme, as: theme)
        set(Setting.appearance, appearance, as: appearance.rawValue)
        set(Setting.accent, accent?.hex ?? "", as: accent?.hex ?? "")
        set(Setting.windowTint, windowTint, as: windowTint)
        set(Setting.appFont, appFont, as: appFont.rawValue)
        set(Setting.appTextSize, textSize, as: textSize.rawValue)
        set(Setting.terminalPalette, palette ?? "", as: palette ?? "")
        set(Setting.terminalFont, terminalFont, as: terminalFont)
        set(Setting.terminalFontSize, terminalFontSize, as: terminalFontSize)
    }

    /// A theme brings its own colours; fonts, sizes and the strength of the tint stay.
    public mutating func pick(_ theme: Theme) { self.theme = theme.id; accent = nil; palette = nil }

    /// A theme of the user's own with the colours that are on the screen now.
    public func asTheme(named name: String, from base: Theme) -> Theme {
        var theme = Theme(id: ThemeStore.newID(), name: name, light: base.light, dark: base.dark, terminal: base.terminal)
        if let accent {
            theme.light.accent = accent; theme.dark.accent = accent
        }
        theme.light.button = nil; theme.dark.button = nil // isn't in the file either
        if let palette { theme.light.terminal = palette; theme.dark.terminal = palette }
        if theme.light.terminal != Theme.ownTerminal, theme.dark.terminal != Theme.ownTerminal { theme.terminal = nil }
        return theme
    }
}
