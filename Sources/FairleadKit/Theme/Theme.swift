import Foundation

/// The colours of the app, for light and dark. Everything else is worked out from these few,
/// so there is little in a theme that can clash.
public struct Theme: Hashable, Sendable, Identifiable {
    public struct Side: Hashable, Sendable {
        /// Laid over the frosted window.
        public var tint: RGB
        /// Links, symbols and the current choice.
        public var accent: RGB
        /// The id of a built-in palette, or `Theme.ownTerminal`.
        public var terminal: String
        /// Behind the white text of a button. Without it, it is a darker accent.
        var button: RGB?
    }

    /// A side that uses `Theme.terminal`.
    public static let ownTerminal = "inline"

    public let id: String
    public var name: String
    public var light: Side, dark: Side
    /// A palette that belongs to this theme.
    public var terminal: TerminalPalette?

    public var isBuiltIn: Bool { Self.builtIn.contains { $0.id == id } }

    public func side(dark isDark: Bool) -> Side { isDark ? dark : light }

    public func palette(dark isDark: Bool) -> TerminalPalette {
        let wanted = side(dark: isDark).terminal
        if wanted == Self.ownTerminal, let terminal { return terminal.corrected }
        return .builtIn(wanted) ?? .classic
    }
}

extension Theme {
    private init(_ id: String, _ name: String, dark: UInt32, light: UInt32, accent: UInt32, terminal: String, lightTerminal: String = "sea-chart") {
        self.init(id: id, name: name, light: Side(tint: RGB(light), accent: RGB(accent), terminal: lightTerminal),
                  dark: Side(tint: RGB(dark), accent: RGB(accent), terminal: terminal))
    }

    /// The look Fairlead has always had.
    public static let fairlead = Theme(
        id: "fairlead", name: "Fairlead",
        light: Side(tint: RGB(0xEDF7FC), accent: RGB(0x0A596B), terminal: "classic", button: RGB(0x0D6B82)),
        dark: Side(tint: RGB(0x0A1A24), accent: RGB(0x87D9E8), terminal: "classic", button: RGB(0x0D6B82)))

    public static let builtIn: [Theme] = [
        fairlead,
        Theme("night-watch", "Night Watch", dark: 0x0D1430, light: 0xEEF1FB, accent: 0xE0A030, terminal: "night-watch"),
        Theme("dry-dock", "Dry Dock", dark: 0x1D1E20, light: 0xF2F2F1, accent: 0xE8743B, terminal: "graphite"),
        Theme("kelp", "Kelp", dark: 0x0B2019, light: 0xEDF6F0, accent: 0x4FB286, terminal: "kelp"),
        Theme("sea-fog", "Sea Fog", dark: 0x26313A, light: 0xE6ECF0, accent: 0x5B8DEF, terminal: "harbor"),
        Theme("copper", "Copper", dark: 0x26160F, light: 0xFAF0EA, accent: 0xCF7F4F, terminal: "graphite"),
        Theme("dusk", "Dusk", dark: 0x211530, light: 0xF5EFFB, accent: 0xA87BE0, terminal: "night-watch"),
        Theme("signal", "Signal", dark: 0x000000, light: 0xFFFFFF, accent: 0xFFD400, terminal: "signal", lightTerminal: "signal"),
    ]
}

/// The colours as they are drawn: a theme and the user's own changes, corrected so that they can be read.
public struct Look: Hashable, Sendable {
    public let tint: RGB, accent: RGB, button: RGB
    public let terminal: TerminalPalette
    /// Whether the accent had to be changed to stay readable.
    public let isAccentAdjusted: Bool

    public init(theme: Theme, accent own: RGB? = nil, palette: String? = nil, dark: Bool) {
        let side = theme.side(dark: dark), ink: RGB = dark ? .white : .black
        // macOS writes white on dark windows and black on light ones, whatever the theme says.
        var tint = side.tint, part = 0.0
        while tint.contrast(with: ink) < 9, part < 1 {
            part = min(part + 0.04, 1)
            tint = side.tint.mixed(with: dark ? .black : .white, by: part)
        }
        self.tint = tint
        let wanted = own ?? side.accent
        accent = wanted.readable(on: Self.surface(on: tint, dark: dark))
        isAccentAdjusted = accent != wanted
        // The text on buttons is always white.
        button = own == nil ? side.button ?? Self.behindWhite(wanted) : Self.behindWhite(wanted)
        terminal = palette.flatMap(TerminalPalette.builtIn) ?? theme.palette(dark: dark)
    }

    /// The panels and fields that lie on the tint, where they differ most from it.
    static func surface(on tint: RGB, dark: Bool) -> RGB { tint.mixed(with: dark ? .white : .black, by: dark ? 0.16 : 0.09) }

    private static func behindWhite(_ color: RGB) -> RGB {
        var part = 0.0, result = color
        while result.contrast(with: .white) < 4.5, part < 1 { part = min(part + 0.04, 1); result = color.mixed(with: .black, by: part) }
        return result
    }
}
