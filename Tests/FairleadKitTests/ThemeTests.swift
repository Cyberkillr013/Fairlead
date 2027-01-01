import Foundation
import Testing
@testable import FairleadKit

@Suite struct ColorTests {
    @Test func readsOnlyPlainHexColors() {
        #expect(RGB(hex: "#1a2B3c") == RGB(red: 0x1A, green: 0x2B, blue: 0x3C))
        #expect(RGB(0x010203).hex == "#010203")
        for text in ["", "#", "#fff", "1a2b3c", "#1a2b3", "#1a2b3c4", "#+a2b3c", "#1a2b3g", "#１２３４５６", " #1a2b3", "red"] { #expect(RGB(hex: text) == nil, "\(text)") }
    }

    @Test func contrastIsWCAGs() {
        #expect(abs(RGB.black.contrast(with: .white) - 21) < 0.001)
        #expect(RGB(0x123456).contrast(with: RGB(0x123456)) == 1)
        #expect(abs(RGB(0x777777).contrast(with: .white) - 4.48) < 0.01, "the usual example of just not enough")
    }

    @Test func readableChangesOnlyWhatIsNeeded() {
        #expect(RGB(0xFFD28A).readable(on: RGB(0x0D141A)) == RGB(0xFFD28A))
        for back in [RGB.black, .white, RGB(0x777777), RGB(0x24507A), RGB(0xFFD400)] {
            for color in [RGB.black, .white, RGB(0x777777), RGB(0xFF0000), back] { #expect(color.readable(on: back).contrast(with: back) >= 4.5, "\(color.hex) on \(back.hex)") }
        }
    }
}

@Suite struct ThemeTests {
    private static let accents: [RGB?] = [nil, .black, .white, RGB(0x777777), RGB(0xFF0000), RGB(0x0000FF), RGB(0xFFFF00), RGB(0x2F9FB5)]

    /// What must not change for people who never touch any of this.
    @Test func theStandardLookIsTheOldOne() {
        let dark = Look(theme: .fairlead, dark: true), light = Look(theme: .fairlead, dark: false)
        #expect([dark.tint, dark.accent, dark.button] == [RGB(0x0A1A24), RGB(0x87D9E8), RGB(0x0D6B82)])
        #expect([light.tint, light.accent, light.button] == [RGB(0xEDF7FC), RGB(0x0A596B), RGB(0x0D6B82)])
        #expect(!dark.isAccentAdjusted && !light.isAccentAdjusted)
        #expect(dark.terminal == .classic && light.terminal == .classic)
        #expect(TerminalPalette.classic.selectedText == .black)
    }

    @Test(arguments: Theme.builtIn, [true, false])
    func everyThemeCanBeRead(theme: Theme, dark: Bool) {
        for accent in Self.accents {
            let look = Look(theme: theme, accent: accent, dark: dark), surface = Look.surface(on: look.tint, dark: dark), what = "\(theme.name) \(dark) \(accent?.hex ?? "")"
            #expect((dark ? RGB.white : .black).contrast(with: surface) >= 4.5, "text, \(what)")
            #expect(look.accent.contrast(with: surface) >= 4.5 && look.accent.contrast(with: look.tint) >= 4.5, "accent, \(what)")
            #expect(look.button.contrast(with: .white) >= 4.5, "button, \(what)")
        }
        #expect(look(theme, dark).tint == theme.side(dark: dark).tint, "the built-in tints need no correction")
    }

    private func look(_ theme: Theme, _ dark: Bool) -> Look { Look(theme: theme, dark: dark) }

    @Test func everyPaletteCanBeRead() {
        #expect(Set(TerminalPalette.builtIn.map(\.id)).count == TerminalPalette.builtIn.count)
        for palette in TerminalPalette.builtIn {
            #expect(palette.ansi.count == 16)
            #expect(palette.foreground.contrast(with: palette.background) >= 7)
            #expect(palette.selectedText.contrast(with: palette.selection) >= 4.5, "\(palette.name) selection")
            #expect(palette.cursor.contrast(with: palette.background) >= 3)
            guard palette.id != "classic" else { continue } // stays exactly as it was
            #expect(palette.corrected == palette, "\(palette.name) is readable as it is")
            for i in [7, 15] { #expect(palette.ansi[i].contrast(with: palette.background) >= 4.5, "\(palette.name) \(i)") }
            #expect(palette.ansi[8].contrast(with: palette.background) >= 3, "\(palette.name) gray")
        }
    }

    @Test func aHopelessThemeIsCorrected() throws {
        let gray = RGB(0x808080)
        let palette = TerminalPalette(id: Theme.ownTerminal, name: "x", background: gray, foreground: gray, cursor: gray, selection: gray, ansi: Array(repeating: gray, count: 16))
        let side = Theme.Side(tint: gray, accent: gray, terminal: Theme.ownTerminal), theme = Theme(id: "own-x", name: "x", light: side, dark: side, terminal: palette)
        for dark in [true, false] {
            let look = Look(theme: theme, dark: dark), ink: RGB = dark ? .white : .black
            #expect(look.tint.contrast(with: ink) >= 9 && look.isAccentAdjusted)
            #expect(look.terminal.foreground.contrast(with: gray) >= 4.5)
            for i in TerminalPalette.textColors { #expect(look.terminal.ansi[i].contrast(with: gray) >= 4.5) }
        }
    }

    @Test func filesComeBackTheSame() throws {
        var theme = Theme(id: "own-1", name: "Läntern 🏮", light: Theme.builtIn[1].light, dark: Theme.builtIn[1].dark, terminal: nil)
        #expect(try Theme(file: theme.file, id: "own-1") == theme)
        theme.dark.terminal = Theme.ownTerminal
        theme.terminal = TerminalPalette(id: Theme.ownTerminal, name: "From theme", background: .black, foreground: .white, cursor: .white, selection: RGB(0x333333), ansi: (0..<16).map { RGB($0 * 0x101010) })
        #expect(try Theme(file: theme.file, id: "own-1") == theme)
    }

    @Test func strangeFilesAreRefused() throws {
        let good = try #require(String(data: Theme.builtIn[1].file, encoding: .utf8))
        #expect(throws: Never.self) { try Theme(file: Data(good.utf8), id: "own-1") }
        let changes = [
            ("\"format\" : 1", "\"format\" : 2"), ("\"format\" : 1", "\"format\" : \"1\""), ("\"format\" : 1", "\"format\" : 1, \"script\" : \"x\""),
            ("Night Watch", ""), ("Night Watch", String(repeating: "x", count: 41)), ("Night Watch", "a\\u0007b"), ("Night Watch", "a\\u202Eb"),
            ("#0d1430", "url(x)"), ("#0d1430", "#0d143"), ("\"terminal\" : \"night-watch\"", "\"terminal\" : \"../x\""),
            ("\"terminal\" : \"night-watch\"", "\"terminal\" : \"inline\""), ("\"dark\"", "\"dork\""), ("\"tint\"", "\"image\""),
        ]
        for (old, new) in changes {
            #expect(good.contains(old))
            #expect(throws: ThemeError.self, "\(new)") { try Theme(file: Data(good.replacing(old, with: new).utf8), id: "own-1") }
        }
        for text in ["", "[]", "null", "{}", "{\"format\":1}", String(repeating: "[", count: 60_000)] { #expect(throws: ThemeError.self) { try Theme(file: Data(text.utf8), id: "own-1") } }
        #expect(throws: ThemeError.self) { try Theme(file: Data((good + String(repeating: " ", count: 70_000)).utf8), id: "own-1") }
    }
}

@Suite final class ThemeStoreTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
    deinit { try? FileManager.default.removeItem(at: folder) }

    @Test func keepsThemesAndSkipsBrokenOnes() throws {
        let store = ThemeStore(folder: folder)
        #expect(store.load().themes.isEmpty, "no folder yet")
        var theme = StyleChoice().asTheme(named: "Mine", from: .fairlead)
        try store.save(theme)
        try Data("broken".utf8).write(to: folder.appending(path: "own-broken.json"))
        try Data(count: 5_000_000).write(to: folder.appending(path: "own-huge.json"))
        try theme.file.write(to: folder.appending(path: "fairlead.json"))
        try FileManager.default.createDirectory(at: folder.appending(path: "own-folder.json"), withIntermediateDirectories: true)
        #expect(store.load().themes == [theme])
        #expect(Set(store.load().unreadable) == ["own-broken.json", "own-huge.json", "fairlead.json", "own-folder.json"], "a file can't replace a built-in theme")
        theme.name = "Renamed"
        try store.save(theme)
        #expect(store.load().themes.map(\.name) == ["Renamed"])
        #expect(try ThemeStore.open(folder.appending(path: "fairlead.json")).id != theme.id, "an imported theme never replaces one")
        try store.delete(theme.id)
        #expect(store.load().themes.isEmpty)
    }

    @Test func refusesNamesThatLeaveTheFolder() throws {
        let store = ThemeStore(folder: folder), side = Theme.fairlead.dark
        for id in ["../own-x", "fairlead", "own-", "own-../x", ""] { #expect(throws: ThemeError.self, "\(id)") { try store.save(Theme(id: id, name: "x", light: side, dark: side, terminal: nil)) } }
        #expect(throws: ThemeError.self) { try store.save(Theme(id: "own-x", name: " ", light: side, dark: side, terminal: nil)) }
    }
}

@MainActor @Suite struct StyleChoiceTests {
    private let suite = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())").path

    @Test func isKeptInThePreferences() throws {
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        #expect(StyleChoice(from: store) == StyleChoice())
        var choice = StyleChoice()
        choice.theme = "kelp"; choice.appearance = .dark; choice.accent = RGB(0x123456); choice.windowTint = 0.7
        choice.appFont = .serif; choice.textSize = .large; choice.palette = "signal"; choice.terminalFont = "Menlo-Regular"; choice.terminalFontSize = 18
        choice.save(to: store)
        #expect(StyleChoice(from: store) == choice)
        StyleChoice().save(to: store)
        #expect(StyleChoice(from: store) == StyleChoice())
        #expect(store.persistentDomain(forName: suite)?.isEmpty ?? true, "nothing is stored for what is as it comes")
    }

    @Test func nonsenseInThePreferencesCountsAsNotSet() throws {
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for name in ["appearance", "accentColor", "appFont", "appTextSize", "terminalPalette"] { store.set("nonsense", forKey: name) }
        store.set(Double.nan, forKey: "frostTint")
        #expect(StyleChoice(from: store) == StyleChoice())
        store.set(7.5, forKey: "frostTint"); store.set(900, forKey: "terminalFontSize")
        #expect(StyleChoice(from: store).windowTint == 0.9 && StyleChoice(from: store).terminalFontSize == 32)
    }

    @Test func aSavedThemeLooksLikeWhatWasOnTheScreen() throws {
        for base in Theme.builtIn {
            for (accent, palette) in [(nil, nil), (RGB(0x5B8DEF), nil), (RGB(0xFFD400), "kelp")] as [(RGB?, String?)] {
                var choice = StyleChoice()
                choice.pick(base); choice.accent = accent; choice.palette = palette
                let saved = choice.asTheme(named: "Mine", from: base)
                #expect(try Theme(file: saved.file, id: saved.id) == saved)
                for dark in [true, false] {
                    let old = Look(theme: base, accent: accent, palette: palette, dark: dark), new = Look(theme: saved, dark: dark)
                    #expect(new.tint == old.tint && new.accent == old.accent && new.terminal == old.terminal, "\(base.name)")
                }
            }
        }
    }

    @Test func pickingAThemeKeepsFontsAndTint() {
        var choice = StyleChoice()
        choice.appFont = .mono; choice.windowTint = 0.8; choice.terminalFontSize = 20; choice.accent = .white; choice.palette = "kelp"
        choice.pick(Theme.builtIn[2])
        #expect(choice.theme == "dry-dock" && choice.accent == nil && choice.palette == nil)
        #expect(choice.appFont == .mono && choice.windowTint == 0.8 && choice.terminalFontSize == 20)
    }

    @Test func folderColorsAreInherited() throws {
        struct NoVault: PasswordVault {
            func password(for id: String) throws -> String? { nil }
            func setPassword(_ password: String, for id: String) throws {}
            func deletePassword(for id: String) throws {}
            func storedIDs() throws -> Set<String> { [] }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = try Library(path: folder.appending(path: "connections.json").path, vault: NoVault())
        let top = try library.save(Item(new: .folder, name: "top", own: [.tabColor: "#e5484d"])), inner = try library.save(Item(new: .folder, name: "inner", parent: top))
        let a = try library.save(Item(new: .ssh, name: "a", host: "a.example", parent: inner)), b = try library.save(Item(new: .ssh, name: "b", host: "b.example", parent: inner, own: [.tabColor: "#2f9e6b"]))
        let none = try library.save(Item(new: .ssh, name: "none", host: "c.example", parent: inner, own: [.tabColor: ""])), out = try library.save(Item(new: .ssh, name: "out", host: "d.example"))
        let red = RGB(0xE5484D)
        #expect(library.tabColors() == [top: red, inner: red, a: red, b: RGB(0x2F9E6B)])
        for id in [top, inner, a, b, none, out] { #expect(library.tabColors()[id] == RGB(hex: library.resolve(.tabColor, for: id).value), "the same as the core says") }
    }
}
