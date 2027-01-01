import SwiftUI
import AppKit
import UniformTypeIdentifiers
import FairleadKit

extension AppModel {
    func toggleStudio() { withAnimation(.snappy) { showsStudio.toggle() } }
}

/// Opens the Studio in the main window, for the settings pages.
struct CustomizeButton: View {
    let model: AppModel?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Customize…") {
            openWindow(id: "main")
            if model?.showsStudio == false { model?.toggleStudio() }
        }
        .disabled(model == nil)
    }
}

/// Themes, colors and fonts, next to the sessions they change.
struct StudioPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    private var style: Style { .shared }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Studio").font(.app(.title3).bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                IconButton("Close the Studio", "xmark") { model.toggleStudio() }
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ThemePicker()
                    accent
                    window
                    text
                    terminal
                    FolderColors()
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            HStack {
                Button("Undo") { style.undo(in: model) }.disabled(!style.canUndo)
                Button("Reset") { style.change { $0 = StyleChoice() } }.disabled(style.choice == StyleChoice())
                    .help("Back to how Fairlead comes. Folder colors stay, and you can undo it.")
                Spacer()
                SaveThemeButton()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
        }
        .frame(width: 320)
        .clipShape(.rect(cornerRadius: Metrics.panelRadius))
        .onExitCommand { model.toggleStudio() }
        .accessibilityElement(children: .contain).accessibilityLabel("Studio")
    }

    // MARK: Color

    private static let accents: [(name: String, color: RGB)] = [
        ("Teal", RGB(0x2F9FB5)), ("Blue", RGB(0x5B8DEF)), ("Violet", RGB(0xA87BE0)), ("Red", RGB(0xE0565B)), ("Orange", RGB(0xE8743B)), ("Amber", RGB(0xE0A030)), ("Green", RGB(0x4FB286)),
    ]

    private var accent: some View {
        let shown = scheme == .dark ? style.dark : style.light, own = style.choice.accent
        return StudioSection("Accent color") {
            HStack(spacing: 5) {
                Swatch(name: "The theme's own", color: Look(theme: style.theme, dark: scheme == .dark).accent, isChosen: own == nil) { style.change { $0.accent = nil } }
                Divider().frame(height: 18)
                ForEach(Self.accents, id: \.name) { accent in
                    Swatch(name: accent.name, color: accent.color, isChosen: own == accent.color) { style.change { $0.accent = accent.color } }
                }
                Spacer(minLength: 0)
                ColorPicker("Custom accent color", selection: Binding(get: { Color(own ?? shown.accent) }, set: { color in
                    if let color = RGB(color) { style.change("accent") { $0.accent = color } }
                }), supportsOpacity: false).labelsHidden()
            }
            if own != nil {
                Text(shown.isAccentAdjusted ? "Adjusted a little so it stays easy to read." : "Easy to read on this theme.").font(.app(.callout)).foregroundStyle(.secondary)
            }
        }
    }

    private var window: some View {
        StudioSection("Window") {
            Picker("Appearance", selection: style.binding(\.appearance)) {
                Text("System").tag(Appearance.system)
                Text("Light").tag(Appearance.light)
                Text("Dark").tag(Appearance.dark)
            }
            .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible)
            Slider(value: style.binding(\.windowTint, "windowTint"), in: 0...0.9) { Text("Window tint") } minimumValueLabel: { Text("Clear").foregroundStyle(Color.secondary) } maximumValueLabel: { Text("Tinted").foregroundStyle(Color.secondary) }
                .labelsHidden()
        }
    }

    // MARK: Fonts

    private var text: some View {
        StudioSection("Text") {
            Choice("Font") {
                Picker("App font", selection: style.binding(\.appFont)) { ForEach(AppFont.allCases, id: \.self) { Text($0.title) } }
            }
            Choice("Size") {
                Picker("App text size", selection: style.binding(\.textSize)) { ForEach(AppTextSize.allCases, id: \.self) { Text($0.title) } }
            }
        }
    }

    private var terminal: some View {
        StudioSection("Terminal") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(palettes) { palette in
                    PaletteTile(palette: palette, isChosen: palette == style.terminal) {
                        // The theme's own palette is no choice of the user's, so it changes with the theme.
                        style.change { $0.palette = palette == style.theme.palette(dark: scheme == .dark) ? nil : palette.id }
                    }
                }
            }
            Choice("Font") {
                Picker("Terminal font", selection: style.binding(\.terminalFont)) {
                    Text("SF Mono").tag("")
                    ForEach(NSFont.terminalChoices) { Text($0.title).tag($0.id) }
                    if !style.choice.terminalFont.isEmpty, !NSFont.terminalChoices.contains(where: { $0.id == style.choice.terminalFont }) {
                        Text("\(style.choice.terminalFont) (not installed)").tag(style.choice.terminalFont)
                    }
                }
            }
            Choice("Size") {
                HStack(spacing: 6) {
                    Text("\(style.choice.terminalFontSize) points").monospacedDigit().accessibilityHidden(true)
                    Stepper("Terminal font size", value: style.binding(\.terminalFontSize, "terminalFontSize"), in: 9...32)
                        .accessibilityValue("\(style.choice.terminalFontSize) points")
                }
            }
        }
    }

    /// The built-in ones, after the theme's own if it brings one.
    private var palettes: [TerminalPalette] {
        let own = style.theme.palette(dark: scheme == .dark)
        return (own.id == Theme.ownTerminal ? [own] : []) + TerminalPalette.builtIn
    }
}

private struct StudioSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.app(.headline)).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A control with its name in front. The control has the full name for VoiceOver.
private struct Choice<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) { self.title = title; self.content = content() }

    var body: some View {
        HStack {
            Text(title).foregroundStyle(.secondary).accessibilityHidden(true)
            Spacer()
            content.labelsHidden().fixedSize()
        }
    }
}

/// A round color to click. The ring, not the color, shows which one is chosen.
private struct Swatch: View {
    let name: String
    /// `nil` for no color.
    let color: RGB?
    let isChosen: Bool, pick: () -> Void

    var body: some View {
        Button(action: pick) {
            ZStack {
                if let color { Circle().fill(Color(color)) } else { Image(systemName: "circle.slash").foregroundStyle(.secondary) }
            }
            .frame(width: 16, height: 16).padding(4)
            .overlay { Circle().strokeBorder(.primary, lineWidth: isChosen ? 2 : 0) }
            .contentShape(.circle)
        }
        .buttonStyle(.plain).help(name).accessibilityLabel(name).accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

private struct PaletteTile: View {
    let palette: TerminalPalette, isChosen: Bool, pick: () -> Void

    var body: some View {
        Button(action: pick) {
            VStack(alignment: .leading, spacing: 6) {
                Text(palette.name).font(.system(size: 11)).lineLimit(1).foregroundStyle(Color(palette.foreground))
                HStack(spacing: 3) {
                    ForEach(1..<7, id: \.self) { RoundedRectangle(cornerRadius: 2).fill(Color(palette.ansi[$0])).frame(width: 9, height: 9) }
                }
            }
            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(palette.background), in: .rect(cornerRadius: 9))
            .overlay { TileRing(isChosen: isChosen) }
        }
        .buttonStyle(.plain).accessibilityLabel("\(palette.name) terminal colors").accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

private struct TileRing: View {
    let isChosen: Bool
    var body: some View { RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(isChosen ? 1 : 0.2), lineWidth: isChosen ? 2 : 1) }
}

// MARK: Themes

private struct ThemePicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var scheme
    @ViewState private var renaming: Theme?
    @ViewState private var name = ""
    @ViewState private var deleting: Theme?
    private var style: Style { .shared }

    var body: some View {
        StudioSection("Theme") {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), alignment: .center, spacing: 10) {
                ForEach(style.themes) { theme in
                    ThemeTile(theme: theme, isDark: scheme == .dark, isChosen: theme.id == style.theme.id) { style.change { $0.pick(theme) } }
                        .contextMenu {
                            Button("Export…") { export(theme) }
                            if !theme.isBuiltIn {
                                Button("Rename…") { name = theme.name; renaming = theme }
                                Button("Delete…") { deleting = theme }
                            }
                        }
                }
            }
            Button("Import Theme…", action: open).controlSize(.small)
            if !style.unreadable.isEmpty {
                Text("Couldn't read \(style.unreadable.prefix(3).joined(separator: ", "))\(style.unreadable.count > 3 ? " and \(style.unreadable.count - 3) more" : "") in the themes folder.")
                    .font(.app(.callout)).foregroundStyle(Color.caution).fixedSize(horizontal: false, vertical: true)
            }
        }
        .alert("Rename Theme", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { theme in
            TextField("Name", text: $name)
            Button("Rename") { if let new = Theme.cleanName(name) { model.attempt("Couldn't rename the theme") { try style.rename(theme, to: new) } } }
                .disabled(Theme.cleanName(name) == nil)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { theme in
            Button("Delete", role: .destructive) { model.attempt("Couldn't delete the theme") { try style.delete(theme) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("You can't undo this. Export the theme first if you may want it back.") }
    }

    private func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a Fairlead theme. It can only change colors."
        panel.prompt = "Import"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        model.attempt("Couldn't import the theme") { try style.importTheme(file) }
    }

    private func export(_ theme: Theme) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = theme.name.replacing("/", with: "-").replacing(":", with: "-") + ".json"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        model.attempt("Couldn't export the theme") { try theme.file.write(to: file, options: .atomic) }
    }
}

/// A small window in the theme's real colors.
private struct ThemeTile: View {
    let theme: Theme, isDark: Bool, isChosen: Bool, pick: () -> Void

    var body: some View {
        let look = Look(theme: theme, dark: isDark), ink: RGB = isDark ? .white : .black
        Button(action: pick) {
            VStack(spacing: 5) {
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 3).fill(Color(look.tint.mixed(with: ink, by: 0.16))).frame(width: 14)
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().fill(Color(look.accent)).frame(width: 24, height: 4)
                        Capsule().fill(Color(look.terminal.foreground)).frame(width: 15, height: 4)
                        Spacer(minLength: 0)
                    }
                    .padding(5).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(look.terminal.background), in: .rect(cornerRadius: 3))
                }
                .padding(5).frame(height: 44)
                .background(Color(look.tint), in: .rect(cornerRadius: 9))
                .overlay { TileRing(isChosen: isChosen) }
                Text(theme.name).font(.system(size: 11)).lineLimit(1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain).help(theme.name).accessibilityLabel(theme.name).accessibilityAddTraits(isChosen ? .isSelected : [])
    }
}

private struct SaveThemeButton: View {
    @ViewState private var asks = false
    @ViewState private var name = ""
    @ViewState private var problem = ""

    var body: some View {
        Button("Save as Theme…") { name = ""; problem = ""; asks = true }
            .buttonStyle(.borderedProminent).tint(.accentFill)
            .popover(isPresented: $asks, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder).onSubmit(save)
                    Text("Saves the colors. Fonts and sizes stay as they are when you switch themes.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
                    HStack {
                        Spacer()
                        Button("Cancel") { asks = false }.keyboardShortcut(.cancelAction)
                        Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(Theme.cleanName(name) == nil)
                    }
                }
                .padding(16).frame(width: 280)
            }
    }

    private func save() {
        guard let name = Theme.cleanName(name) else { return }
        do { try Style.shared.saveTheme(named: name); asks = false } catch { problem = userMessage(error) }
    }
}

// MARK: Folder colors

private struct FolderColors: View {
    @Environment(AppModel.self) private var model

    private static let colors: [(name: String, color: RGB)] = [
        ("Red", RGB(0xE5484D)), ("Amber", RGB(0xE0A030)), ("Green", RGB(0x2F9E6B)), ("Blue", RGB(0x4A7FE0)), ("Violet", RGB(0x9A6BD8)),
    ]

    var body: some View {
        let folders = model.library.items.filter { $0.isFolder && $0.parent == nil }
        StudioSection("Folder colors") {
            Text("Shown in the tree, on the tab and above the session.").font(.app(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if folders.isEmpty { Text("You have no folders yet.") }
            ForEach(folders) { folder in
                let now = folder.own[.tabColor].flatMap(RGB.init(hex:))
                HStack(spacing: 1) {
                    Text(folder.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Swatch(name: "\(folder.name): no color", color: nil, isChosen: now == nil) { Style.shared.setColor(nil, of: folder.id, in: model) }
                    ForEach(Self.colors, id: \.name) { choice in
                        Swatch(name: "\(folder.name): \(choice.name.lowercased())", color: choice.color, isChosen: now == choice.color) { Style.shared.setColor(choice.color, of: folder.id, in: model) }
                    }
                    // One that was set somewhere else, for example by an import.
                    if let now, !Self.colors.contains(where: { $0.color == now }) { Swatch(name: "\(folder.name): \(now.hex)", color: now, isChosen: true) {} }
                }
            }
        }
    }
}

extension RGB {
    /// From the color panel, which may be in another color space.
    init?(_ color: Color) {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        func part(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        self.init(red: part(c.redComponent), green: part(c.greenComponent), blue: part(c.blueComponent))
    }
}
