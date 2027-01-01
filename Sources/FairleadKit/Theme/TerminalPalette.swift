import Foundation

/// The colours of a terminal.
public struct TerminalPalette: Hashable, Sendable, Identifiable {
    public let id: String, name: String
    public var background: RGB, foreground: RGB, cursor: RGB, selection: RGB
    /// Black, red, green, yellow, blue, magenta, cyan, white, and the same again brighter.
    public var ansi: [RGB]

    public var isDark: Bool { background.contrast(with: .white) >= background.contrast(with: .black) }

    public var selectedText: RGB {
        if foreground.contrast(with: selection) >= 4.5 { return foreground }
        return selection.contrast(with: .black) >= selection.contrast(with: .white) ? .black : .white
    }

    /// The colours that text is written in. Black and white are left out: programs also use them as backgrounds.
    static let textColors = [1, 2, 3, 4, 5, 6, 9, 10, 11, 12, 13, 14]

    /// The same palette with every text colour readable, for palettes that Fairlead didn't make.
    public var corrected: TerminalPalette {
        var palette = self
        palette.foreground = foreground.readable(on: background)
        for i in Self.textColors where ansi.indices.contains(i) { palette.ansi[i] = ansi[i].readable(on: background) }
        return palette
    }
}

extension TerminalPalette {
    /// Fills in the shades between six colours, the text and the background.
    private init(_ id: String, _ name: String, background: UInt32, foreground: UInt32, cursor: UInt32, selection: UInt32, _ colors: [UInt32]) {
        let back = RGB(background), text = RGB(foreground), six = colors.map(RGB.init)
        let isDark = back.contrast(with: .white) >= back.contrast(with: .black)
        let bright = six.map { $0.mixed(with: isDark ? .white : .black, by: isDark ? 0.3 : 0.18) }
        // "White" is text here even in a light palette, where real white couldn't be seen.
        let black = isDark ? back.mixed(with: text, by: 0.16) : text
        self.init(id: id, name: name, background: back, foreground: text, cursor: RGB(cursor), selection: RGB(selection),
                  ansi: [black] + six + [text.mixed(with: back, by: 0.18)] + [text.mixed(with: back, by: isDark ? 0.45 : 0.3)] + bright + [text.mixed(with: isDark ? .white : .black, by: 0.5)])
    }

    /// What Fairlead has always used, down to the last shade.
    public static let classic = TerminalPalette(
        id: "classic", name: "Classic", background: RGB(0x0D141A), foreground: RGB(0xDEEBF0), cursor: RGB(0x87D9E8), selection: RGB(0x00A6B2),
        ansi: [0x000000, 0xC23621, 0x25BC24, 0xADAD27, 0x492EE1, 0xD338D3, 0x33BBC8, 0xCBCCCD,
               0x818383, 0xFC391F, 0x31E722, 0xEAEC23, 0x5833FF, 0xF935F8, 0x14F0F0, 0xE9EBEB].map(RGB.init))

    public static let builtIn: [TerminalPalette] = [
        classic,
        TerminalPalette("harbor", "Harbor", background: 0x0D141A, foreground: 0xDEEBF0, cursor: 0x87D9E8, selection: 0x24505C,
                        [0xFF8A80, 0x8FDBB0, 0xFFD28A, 0x8AB8FF, 0xD6A6FF, 0x87D9E8]),
        TerminalPalette("night-watch", "Night Watch", background: 0x0A0F24, foreground: 0xE2E6F7, cursor: 0xF2C14E, selection: 0x2C3A6E,
                        [0xFF8FA0, 0x9AD8A0, 0xF2C14E, 0x93B0FF, 0xCFA3F5, 0x83D3E0]),
        TerminalPalette("graphite", "Graphite", background: 0x18191B, foreground: 0xE6E4E0, cursor: 0xF0935F, selection: 0x4A4642,
                        [0xF38B7C, 0xA9CF8C, 0xEFB563, 0x8FB4D9, 0xD2A3C8, 0x8CC9C0]),
        TerminalPalette("kelp", "Kelp", background: 0x081711, foreground: 0xDBEEE3, cursor: 0x7FDBA6, selection: 0x1F4B38,
                        [0xF59A86, 0x7FDBA6, 0xDFD07A, 0x86BFE6, 0xCBAAEA, 0x7AD8CC]),
        TerminalPalette("sea-chart", "Sea Chart", background: 0xFBFAF4, foreground: 0x23303A, cursor: 0x0F6572, selection: 0xBFE0E6,
                        [0xB3261E, 0x1F6B3D, 0x805300, 0x1F56A8, 0x7C3A9C, 0x0F6572]),
        TerminalPalette("signal", "Signal", background: 0x000000, foreground: 0xFFFFFF, cursor: 0xFFE14D, selection: 0x4D4400,
                        [0xFF7B72, 0x5FE38A, 0xFFE14D, 0x7CC0FF, 0xF0A0FF, 0x5FE6F0]),
    ]

    public static func builtIn(_ id: String) -> TerminalPalette? { builtIn.first { $0.id == id } }
}
