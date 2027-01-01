import SwiftUI
import FairleadKit

@main
struct FairleadApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @ViewState private var launch = Launch()

    var body: some Scene {
        Window("Fairlead", id: "main") {
            Group {
                if let model = launch.model {
                    MainView().environment(model)
                        .onAppear { delegate.model = model }
                        .task { await model.runBackupSchedule() }
                        .modifier(SettingsBehavior(model: model))
                        #if DEBUG
                        .task { await DebugSnapshot.runIfRequested(model) }
                        #endif
                } else {
                    LaunchProblem(launch: launch)
                }
            }
            .preferredColorScheme(Style.shared.choice.appearance.scheme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands { if let model = launch.model { FairleadCommands(model: model) } }

        Settings { SettingsView(model: launch.model).preferredColorScheme(Style.shared.choice.appearance.scheme) }
    }
}

/// Asks before quitting drops open sessions, and ends every ssh process.
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, let count = model.countToConfirmQuitting else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = count == 1 ? "Quit and disconnect 1 session?" : "Quit and disconnect \(count) sessions?"
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) { model?.stopAll() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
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
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.borderedProminent).tint(.accentFill).keyboardShortcut(.defaultAction)
        }
        .frame(minWidth: 520, minHeight: 360)
        .background(Color(nsColor: .windowBackgroundColor)).ignoresSafeArea()
    }
}

extension Appearance {
    var scheme: ColorScheme? {
        switch self { case .system: nil; case .light: .light; case .dark: .dark }
    }
}

struct FairleadCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") { Task { await model.lookForUpdate() } }.disabled(model.updates.current == nil)
        }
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
            Button(model.showsLog ? "Hide Activity Log" : "Show Activity Log") { model.toggleLog() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
            Button(model.showsStudio ? "Close the Studio" : "Customize Fairlead…") { model.toggleStudio() }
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
            Button("Reconnect") { model.reconnectActive() }.keyboardShortcut("r").disabled(!model.canReconnect)
            Divider()
            Button(model.layout.isSplit ? "Merge Panes" : "Split Side by Side") { model.toggleSplit() }
                .keyboardShortcut("\\").disabled(!model.layout.canSplit)
            Button("Next Session") { model.layout.cycle(by: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Session") { model.layout.cycle(by: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
        }
    }
}
