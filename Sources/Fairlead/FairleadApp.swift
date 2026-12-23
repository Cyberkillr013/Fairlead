import SwiftUI
import FairleadKit

@main
struct FairleadApp: App {
    @ViewState private var launch = Launch()
    @AppStorage("appearance") private var appearance = Appearance.system

    var body: some Scene {
        Window("Fairlead", id: "main") {
            Group {
                if let model = launch.model {
                    MainView().environment(model)
                        .task { await model.runBackupSchedule() }
                        #if DEBUG
                        .task { await DebugSnapshot.runIfRequested(model) }
                        #endif
                } else {
                    LaunchProblem(launch: launch)
                }
            }
            .preferredColorScheme(appearance.scheme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands { if let model = launch.model { FairleadCommands(model: model) } }

        Settings { SettingsView(model: launch.model).preferredColorScheme(appearance.scheme) }
    }
}

struct LaunchProblem: View {
    let launch: Launch

    var body: some View {
        ContentUnavailableView {
            Label("Your connections couldn't be opened", systemImage: "exclamationmark.triangle")
        } description: {
            Text(launch.problem)
            if launch.canSetAside { Text("Fairlead hasn't changed the file. You can keep it aside for repair and start with an empty list.") }
        } actions: {
            if launch.canSetAside { Button("Set Aside and Start Empty") { launch.setAsideAndStartEmpty() } }
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
        .frame(minWidth: 520, minHeight: 360)
        .background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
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
        CommandGroup(replacing: .newItem) {
            Button("New Connection…") { model.add(.rdp) }.keyboardShortcut("n")
            Button("New Folder…") { model.add(.folder) }.keyboardShortcut("n", modifiers: [.command, .shift])
        }
        // One window, so Command-W closes the session tab as it does in a browser.
        CommandGroup(replacing: .saveItem) {
            Button("Close Session") { model.closeActive() }
                .keyboardShortcut("w").disabled(model.layout.activeTab == nil)
            Divider()
            Button("Import from mRemoteNG…") { model.showsImport = true }.keyboardShortcut("i", modifiers: [.command, .shift])
            Divider()
            Button("Back Up Now") { model.backUpNow() }
            Button("Restore from Backup…") { model.showsBackups = true }
        }
        CommandGroup(after: .textEditing) {
            Button("Find Connection") { model.focusRequest = .search }.keyboardShortcut("f")
        }
        CommandGroup(before: .sidebar) {
            Button(model.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { model.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
        }
        CommandMenu("Connection") {
            Group {
                Button("Connect") { if let id = model.selection { model.connect(id) } }.keyboardShortcut("o")
                Button("Toggle Favorite") { if let id = model.selection { model.toggleFavorite(id) } }.keyboardShortcut("d")
                Button("Duplicate") { if let id = model.selection { model.duplicate(id) } }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
            .disabled(!model.canConnectSelection)
            Divider()
            Group {
                Button("Edit…") { model.editing = model.selectedItem }.keyboardShortcut("e")
                Button("Delete…") { model.deleting = model.selectedItem }.keyboardShortcut(.delete)
            }
            .disabled(model.selectedItem == nil)
        }
        CommandMenu("Session") {
            Button("Quick Connect") { model.focusRequest = .quickConnect }.keyboardShortcut("k")
            Divider()
            Button(model.layout.isSplit ? "Merge Panes" : "Split Side by Side") { model.toggleSplit() }
                .keyboardShortcut("\\").disabled(!model.layout.canSplit)
            Button("Next Session") { model.layout.cycle(by: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Session") { model.layout.cycle(by: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
        }
    }
}
