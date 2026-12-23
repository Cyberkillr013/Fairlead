import SwiftUI
import FairleadModel

@main
struct FairleadApp: App {
    @ViewState private var model = AppModel()
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some Scene {
        Window("Fairlead", id: "main") {
            MainView()
                .environment(model)
                .preferredColorScheme(appearance.scheme)
                #if DEBUG
                .task { await DebugSnapshot.runIfRequested(model) }
                #endif
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands { FairleadCommands(model: model) }

        Settings { SettingsView().preferredColorScheme(appearance.scheme) }
    }
}

enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    var scheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

struct FairleadCommands: Commands {
    let model: AppModel

    var body: some Commands {
        // One window, so Command-W closes the session tab as it does in a browser.
        CommandGroup(replacing: .saveItem) {
            Button("Close Session") { model.closeActive() }
                .keyboardShortcut("w").disabled(model.layout.activeTab == nil)
        }
        CommandGroup(after: .textEditing) {
            Button("Find Connection") { model.focusRequest = .search }.keyboardShortcut("f")
        }
        CommandGroup(before: .sidebar) {
            Button(model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { model.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandMenu("Session") {
            Button("Connect") { if let id = model.selection { model.connect(id) } }
                .keyboardShortcut("o").disabled(!model.canConnectSelection)
            Button("Quick Connect") { model.focusRequest = .quickConnect }.keyboardShortcut("k")
            Divider()
            Button(model.layout.isSplit ? "Merge Panes" : "Split Side by Side") { model.toggleSplit() }
                .keyboardShortcut("\\").disabled(!model.layout.canSplit)
            Button("Next Session") { model.layout.cycle(by: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Session") { model.layout.cycle(by: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            Divider()
            Button("Toggle Favorite") { if let id = model.selection { model.catalog.toggleFavorite(id) } }
                .keyboardShortcut("d").disabled(!model.canConnectSelection)
        }
    }
}
