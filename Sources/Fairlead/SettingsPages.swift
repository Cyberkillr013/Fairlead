import SwiftUI
import AppKit
import FairleadKit

struct GeneralSettingsView: View {
    @AppStorage(Setting.reopensSessions) private var reopens
    @AppStorage(Setting.confirmCloseTab) private var confirmCloseTab
    @AppStorage(Setting.confirmQuit) private var confirmQuit
    @AppStorage(Setting.singleClickConnects) private var singleClickConnects
    @AppStorage(Setting.singleClickSwitches) private var singleClickSwitches
    @AppStorage(Setting.tracksActiveSession) private var tracksActive
    @AppStorage(Setting.looksForUpdates) private var looksForUpdates

    var body: some View {
        Form {
            Section("Opening and closing") {
                Toggle(isOn: $reopens) {
                    Text("Reopen connections at launch")
                    Text("Connects again to the saved connections that were open when you quit.")
                }
                confirmation("Ask before closing a tab", $confirmCloseTab, always: "Always")
                confirmation("Ask before quitting", $confirmQuit, always: "When any tab is open")
            }
            Section("Connection tree") {
                Toggle("Open a connection with a single click", isOn: $singleClickConnects)
                Toggle(isOn: $singleClickSwitches) {
                    Text("Switch to an open connection with a single click")
                    if singleClickConnects { Text("Included in the setting above.") }
                }
                .disabled(singleClickConnects)
                Toggle("Select the connection of the current tab in the tree", isOn: $tracksActive)
            }
            Section("Updates and privacy") {
                Toggle(isOn: $looksForUpdates) {
                    Text("Look for a new version once a day")
                    Text("Asks GitHub for its number. Nothing about you or your connections is sent, but GitHub sees your IP address, as any website does.")
                }
                Text("No usage data, ever. Apart from this check, Fairlead only connects to the servers you open.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func confirmation(_ title: String, _ value: Binding<ConfirmClosing>, always: String) -> some View {
        Picker(title, selection: value) {
            Text(always).tag(ConfirmClosing.always)
            Text("Only when connected").tag(ConfirmClosing.connected)
            Text("Never").tag(ConfirmClosing.never)
        }
    }
}

struct TabSettingsView: View {
    @AppStorage(Setting.opensTabsNextToCurrent) private var nextToCurrent
    @AppStorage(Setting.tabsShowProtocol) private var showsProtocol
    @AppStorage(Setting.tabsShowUsername) private var showsUsername
    @AppStorage(Setting.doubleClickClosesTab) private var doubleClickCloses
    @AppStorage(Setting.marksQuickConnectTabs) private var marksQuick

    var body: some View {
        Form {
            Section("Behavior") {
                Toggle("Open new tabs next to the current one", isOn: $nextToCurrent)
                Toggle("Close a tab with a double-click", isOn: $doubleClickCloses)
            }
            Section("Title") {
                Toggle("Show the protocol", isOn: $showsProtocol)
                Toggle("Show the username", isOn: $showsUsername)
                Toggle(isOn: $marksQuick) {
                    Text("Mark Quick Connect tabs")
                    Text("A small bolt shows that the connection isn't saved.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct ConnectionSettingsView: View {
    let signIn: DefaultSignIn
    @AppStorage(Setting.quickConnectKind) private var quickKind
    @AppStorage(Setting.defaultUsername) private var username
    @AppStorage(Setting.defaultDomain) private var domain
    @AppStorage(Setting.defaultPasswordSaved) private var hasPassword
    @AppStorage(Setting.connectionTimeout) private var timeout
    @AppStorage(Setting.reconnectSeconds) private var reconnect
    @ViewState private var password = ""
    @ViewState private var problem = ""

    var body: some View {
        Form {
            Section {
                Picker("Quick Connect protocol", selection: $quickKind) {
                    ForEach(QuickConnectKind.allCases, id: \.self) { Text($0.kind.title) }
                }
                Stepper("Give up connecting after \(timeout) seconds", value: $timeout, in: 5...120, step: 5)
                Picker("When a session drops, keep trying for", selection: $reconnect) {
                    Text("Don't try").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                    Text("15 minutes").tag(900)
                }
            }
            Section {
                TextField("Username", text: $username, prompt: Text("None"))
                TextField("Domain", text: $domain, prompt: Text("None"))
                HStack {
                    SecureField("Password", text: $password, prompt: Text(hasPassword ? "Saved in Keychain, type to replace" : "Ask every time"))
                        .onSubmit(savePassword)
                    if !password.isEmpty { Button("Save", action: savePassword) }
                    else if hasPassword { Button("Remove") { attempt { try signIn.removePassword() } } }
                }
                .disabled(username.isEmpty && !hasPassword)
                if let text = warning { Text(text).font(.callout).foregroundStyle(.red) }
            } header: { Text("Default sign-in") } footer: {
                Text("Used by Quick Connect and by connections that have no username themselves and inherit none. The password is kept only in your macOS Keychain, and is only sent together with this username.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    private var warning: String? {
        DefaultSignIn.problem(.username, username) ?? DefaultSignIn.problem(.domain, domain) ?? (problem.isEmpty ? nil : problem)
    }

    private func savePassword() {
        guard !password.isEmpty else { return }
        attempt { try signIn.setPassword(password); password = "" }
    }

    private func attempt(_ change: () throws -> Void) {
        do { try change(); problem = "" } catch { problem = userMessage(error) }
    }
}

struct TerminalSettingsView: View {
    let model: AppModel?
    @AppStorage(Setting.terminalScrollback) private var scrollback
    @AppStorage(Setting.terminalOptionIsMeta) private var optionIsMeta

    var body: some View {
        Form {
            Stepper("Font size: \(Style.shared.choice.terminalFontSize) points", value: Style.shared.binding(\.terminalFontSize, "terminalFontSize"), in: 9...32)
            LabeledContent("Font and colors") { CustomizeButton(model: model) }
            Picker("Scrollback", selection: $scrollback) {
                Text("None").tag(0)
                ForEach([1000, 10_000, 50_000, 100_000], id: \.self) { Text("\($0.formatted()) lines").tag($0) }
            }
            Toggle(isOn: $optionIsMeta) {
                Text("Use Option as the Meta key")
                Text("For shortcuts such as Alt-B in bash or Emacs. Option then no longer types special characters.")
            }
        }
        .formStyle(.grouped)
    }
}

struct LogSettingsView: View {
    let log: ActivityLog
    @AppStorage(Setting.showsLogOnError) private var showsOnError
    @AppStorage(Setting.writesLogFile) private var writesFile
    @ViewState private var problem = ""
    @ViewState private var hasFile = false

    var body: some View {
        Form {
            Section {
                Toggle("Show the activity log when something goes wrong", isOn: $showsOnError)
            } footer: { note("You can always show it with Shift-Command-L.") }
            Section {
                Toggle(isOn: $writesFile) {
                    Text("Also write the log to a file")
                    Text("Only you can read it. It holds about 1 MB, plus one older file.")
                }
                HStack {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: log.file.path)]) }
                    Button("Delete Log Files") {
                        do { try log.file.delete(); problem = "" } catch { problem = userMessage(error) }
                        hasFile = log.file.exists
                    }
                }
                .disabled(!hasFile)
                if let text = log.fileProblem ?? (problem.isEmpty ? nil : problem) { Text(text).font(.callout).foregroundStyle(.red) }
            } footer: { note("The log has names and addresses of connections, but never usernames or passwords.") }
        }
        .formStyle(.grouped)
        .onAppear { hasFile = log.file.exists }
        .onChange(of: log.entries.last?.id) { hasFile = log.file.exists }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }
}
