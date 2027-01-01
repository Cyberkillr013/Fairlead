import SwiftUI
import FairleadKit

/// Adds or edits a connection or folder.
struct Editor: View {
    enum Page: String, CaseIterable { case connection = "Connection", session = "Session", more = "More", security = "Security" }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var item: Item
    @ViewState private var page = Page.connection
    @ViewState private var inheritsPassword: Bool
    @ViewState private var password = ""
    @ViewState private var removesPassword = false
    @ViewState private var inheritsGatewayPassword: Bool
    @ViewState private var gatewayPassword = ""
    @ViewState private var removesGatewayPassword = false
    @ViewState private var port: String
    @ViewState private var problem = ""
    private let original: Item

    init(_ item: Item) {
        original = item
        _item = ViewState(initialValue: item)
        _inheritsPassword = ViewState(initialValue: item.own[.password] == nil)
        _inheritsGatewayPassword = ViewState(initialValue: item.own[.gatewayPassword] == nil)
        _port = ViewState(initialValue: String(item.port))
    }

    private var isNew: Bool { original.id.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Text((isNew ? "New " : "Edit ") + (item.isFolder ? "Folder" : "Connection"))
                .font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 22).padding(.bottom, 10)
            Picker("Page", selection: $page) {
                ForEach(Page.allCases.filter { $0 != .security || !item.isFolder }, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible).padding(.horizontal, 22)
            Form {
                switch page {
                case .connection: general; signIn
                case .session: review; groups(["Web", "Files", "Screen sharing", "Display", "Performance", "Sharing", "Session", "SSH", "Tunnel"])
                case .more: details; groups(["Gateway", "External tools", "Appearance"])
                case .security: security
                }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden).frame(height: 430)
            HStack {
                Text(problem).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(.accentFill)
            }
            .controlSize(.large).padding(.horizontal, 22).padding(.bottom, 20)
        }
        .frame(width: 520)
        .tint(.accentTeal)
        #if DEBUG
        .onAppear { if let start = DebugSnapshot.editorPage { page = start } }
        #endif
    }

    // MARK: Pages

    @ViewBuilder private var general: some View {
        Section {
            TextField("Name", text: $item.name, prompt: Text(item.isFolder ? "" : "server01"))
            if !item.isFolder { TextField("IP address or host name", text: $item.host, prompt: Text("192.0.2.10")) }
            Picker("Folder", selection: $item.parent) {
                Text("Top level").tag(String?.none)
                ForEach(folders) { Text(path(of: $0)).tag(Optional($0.id)) }
            }
            if !item.isFolder {
                Picker("Protocol", selection: $item.kind) {
                    ForEach(connectionKinds(), id: \.self) { Text($0.title) }
                }
                .onChange(of: item.kind) { old, new in
                    if port == String(old.defaultPort) { port = String(new.defaultPort) }
                }
                TextField("Port", text: $port)
            }
        } footer: {
            if !item.isFolder {
                Text("Fill in the name, the IP address, or both. With both, Fairlead connects to the address and shows the name.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var signIn: some View {
        Section {
            ForEach(fieldsFor(kind: item.kind).filter { $0 == .username || $0 == .domain }, id: \.self) { field in
                InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field))
            }
            PasswordRow(field: .password, inherits: $inheritsPassword, text: $password, removes: $removesPassword,
                        hasSaved: original.own[.password] == PasswordMode.saved, inherited: "\(Field.password.display(inherited(.password).value)), \(source(.password))")
        } header: { Text("Sign-in") } footer: {
            Text("Passwords are kept only in your macOS Keychain, never in the connection file.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    /// Commands and SSH options from an import or a backup do nothing until the user
    /// says so here. Shows everything that the button turns on, also what it would
    /// turn on for other connections in the same folder.
    @ViewBuilder private var review: some View {
        let pending = isNew ? [] : model.library.pendingReview(for: original.id)
        let usable = Set(settingGroups(kind: item.kind).flatMap(\.fields))
        if !pending.isEmpty {
            Section {
                ForEach(pending, id: \.self) { setting in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(setting.field.title)
                            if setting.sourceId != original.id { Text(verbatim: "from \(setting.sourceName)").foregroundStyle(.secondary) }
                        }
                        Text(verbatim: setting.value).font(.callout.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        if !usable.contains(setting.field) {
                            Text("Has no effect on this kind of connection, but would if you changed its protocol.").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                if pending.contains(where: \.sourceIsFolder) {
                    Label("Some of these belong to a folder. Turning them on affects every connection in it.", systemImage: "folder")
                        .foregroundStyle(Color.caution)
                }
                Button("I've Checked These, Turn Them On") { model.markReviewed(original.id, shown: pending) }
            } header: {
                Label("Off until you check them", systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
            } footer: {
                Text("These came from an imported file or a backup and can run commands or open ports. Turn them on only if you recognise them.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func groups(_ titles: [String]) -> some View {
        ForEach(settingGroups(kind: item.kind).filter { titles.contains($0.title) }, id: \.title) { group in
            Section(group.title) {
                ForEach(group.fields, id: \.self) { field in
                    switch field {
                    case .gatewayPassword:
                        PasswordRow(field: field, inherits: $inheritsGatewayPassword, text: $gatewayPassword, removes: $removesGatewayPassword,
                                    hasSaved: original.own[field] == PasswordMode.saved, inherited: "\(field.display(inherited(field).value)), \(source(field))")
                    case .tunnel:
                        InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field), options: tunnels)
                    case .toolBefore, .toolAfter, .toolMain:
                        InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field), options: tools(field))
                    default:
                        InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field))
                    }
                }
            }
        }
    }

    private var tunnels: [(value: String, title: String)] {
        var list = [(value: "", title: "Nothing, connect directly")]
        if item.own[.tunnel] == Field.missingTunnel { list.append((Field.missingTunnel, "Deleted connection")) }
        return list + model.library.items.filter { $0.kind == .ssh && $0.id != original.id }.map { ($0.id, $0.name) }
    }

    /// The tools from Settings, plus a chosen one that isn't set up on this Mac.
    private func tools(_ field: Field) -> [(value: String, title: String)] {
        let names = model.tools.store.tools.map(\.name)
        let missing = Set([item.own[field] ?? "", inherited(field).value]).subtracting(names + [""])
        return [("", "None")] + names.map { ($0, $0) } + missing.sorted().map { ($0, "\($0) (not set up on this Mac)") }
    }

    private var details: some View {
        Section("Details") {
            Picker("Icon", selection: $item.icon) {
                Text("Standard").tag(Icon?.none)
                ForEach(Icon.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag(Optional($0)) }
            }
            if !item.isFolder {
                TextField("MAC address, for Wake-on-LAN", text: $item.macAddress, prompt: Text("00:11:22:aa:bb:cc"))
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Notes")
                TextEditor(text: $item.notes).font(.body).frame(height: 70).scrollContentBackground(.hidden)
                    .padding(4).background(.primary.opacity(0.05), in: .rect(cornerRadius: 6)).accessibilityLabel("Notes")
            }
        }
    }

    @ViewBuilder private var security: some View {
        if item.kind == .rdp {
            Section {
                Toggle(isOn: $item.nlaRequired) {
                    Text("Require Network Level Authentication")
                    Text("You sign in before the server opens a desktop.")
                }
                Picker("Minimum TLS version", selection: $item.minTls) { ForEach(MinTls.all, id: \.self) { Text($0.title) } }
                LabeledContent {
                    Image(systemName: "lock.fill").accessibilityLabel("Always on")
                } label: {
                    Text("Verify server certificate")
                    Text("Always on. There is no setting to skip it.")
                }
            }
            if item.hasSecurityException {
                Section {
                    Label("This connection has a security exception. It applies to this connection only and is marked in the tree and the session.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.caution)
                }
            }
        } else if item.kind == .https {
            Section {
                LabeledContent {
                    Image(systemName: "lock.fill").accessibilityLabel("Always on")
                } label: {
                    Text("Verify server certificate")
                    Text("Always on. Fairlead asks before trusting a certificate that your Mac doesn't trust, and refuses a changed one.")
                }
            } footer: {
                Text("Cookies and everything else that pages store are gone when you close the tab.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if item.isUnencrypted {
            Section {
                Label("\(item.kind.title) isn't encrypted. Others on the network can read and change everything, also passwords, and nothing proves that this is the right server.",
                      systemImage: "lock.open.fill").foregroundStyle(Color.caution)
            } footer: {
                Text("To protect it, choose an SSH server close to it under Session, Connect through. Then only the way from there on is open.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Section {
                LabeledContent {
                    Image(systemName: "lock.fill").accessibilityLabel("Always on")
                } label: {
                    Text("Check host key")
                    Text("Always on. Fairlead asks before trusting a new key and refuses a changed one.")
                }
            }
        }
    }

    // MARK: Values

    private var folders: [Item] {
        model.library.items.filter { $0.isFolder && (isNew || !model.library.isInside($0.id, original.id)) }
    }

    private func path(of folder: Item) -> String {
        var names = [folder.name], next = folder.parent
        while let id = next, let parent = model.library[id] { names.insert(parent.name, at: 0); next = parent.parent }
        return names.joined(separator: " › ")
    }

    private func own(_ field: Field) -> Binding<String?> {
        Binding(get: { item.own[field] }, set: { item.own[field] = $0 })
    }

    /// What the chosen folder would supply. An unknown id resolves to the app default.
    private func inherited(_ field: Field) -> Resolved { model.library.resolve(field, for: item.parent ?? "") }

    private func source(_ field: Field) -> String {
        inherited(field).sourceId.flatMap { model.library[$0]?.name }.map { "from \($0)" } ?? "app default"
    }

    private func save() {
        guard let number = UInt16(port), number > 0 || item.isFolder else {
            problem = "Enter a port from 1 to 65535."
            page = .connection
            return
        }
        item.port = number
        let complete = item.completed()
        if item.kind.isWeb, complete.host.contains("/") {
            problem = "Enter a web address without a username, such as https://web.example/page."
            page = .connection
            return
        }
        if !item.isFolder, complete.host.isEmpty {
            problem = "Enter a name or an IP address."
            page = .connection
            return
        }
        if !item.isFolder, item.host.trimmingCharacters(in: .whitespaces).isEmpty, complete.host.contains(where: \.isWhitespace) {
            problem = "“\(complete.name)” can't be used as an address. Enter the IP address or host name too."
            page = .connection
            return
        }
        do {
            model.selection = try model.library.save(
                complete,
                password: change(.password, inherits: inheritsPassword, text: password, removes: removesPassword),
                gatewayPassword: change(.gatewayPassword, inherits: inheritsGatewayPassword, text: gatewayPassword, removes: removesGatewayPassword))
            password = ""
            gatewayPassword = ""
            dismiss()
        } catch { problem = userMessage(error) }
    }
}

extension Editor {
    private func change(_ field: Field, inherits: Bool, text: String, removes: Bool) -> PasswordChange {
        if inherits { return original.own[field] == nil ? .unchanged : .inherit }
        if !text.isEmpty { return .set(text) }
        return original.own[field] == PasswordMode.saved && !removes ? .unchanged : .ask
    }
}

/// A password that lives in the Keychain, with an "inherit" switch.
struct PasswordRow: View {
    let field: Field
    @Binding var inherits: Bool
    @Binding var text: String
    @Binding var removes: Bool
    let hasSaved: Bool, inherited: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Inherit \(field.title.lowercased())", isOn: $inherits)
            if inherits {
                Text(inherited).font(.callout).foregroundStyle(.secondary)
            } else {
                SecureField(field.title, text: $text,
                            prompt: Text(hasSaved && !removes ? "Saved in Keychain, type to replace" : "Leave empty to be asked each time"))
                if hasSaved && !removes { Button("Remove Saved Password") { removes = true }.controlSize(.small) }
            }
        }
    }
}

extension MinTls {
    static let all: [MinTls] = [.tls12, .tls13, .tls10]
    var title: String {
        switch self {
        case .tls10: "1.0 (exception)"
        case .tls12: "1.2 or later"
        case .tls13: "1.3 only"
        }
    }
}

/// One setting with an "inherit" switch.
struct InheritableRow: View {
    let field: Field
    @Binding var value: String?
    let inherited: Resolved, source: String
    /// Choices that the core can't know, such as other connections.
    var options: [(value: String, title: String)] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // With a visible label and the form's own style. Otherwise VoiceOver's press flips it twice.
            Toggle(isOn: Binding(get: { value == nil }, set: { value = $0 ? nil : inherited.value })) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(field.title)
                        if value == nil { Text("\(inherited.value.isEmpty ? "Not set" : title(inherited.value)), \(source)") }
                    }
                    Spacer()
                    Text("Inherit").font(.callout).foregroundStyle(.secondary)
                }
            }
            if let current = value {
                let text = Binding(get: { current }, set: { value = $0 })
                if field == .sshOptions {
                    TextEditor(text: text).font(.body.monospaced()).frame(height: 64).scrollContentBackground(.hidden)
                        .padding(4).background(.primary.opacity(0.05), in: .rect(cornerRadius: 6)).accessibilityLabel(field.title)
                    Text("One Name=Value on each line. Options that could run programs or weaken the server check are refused.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !choices.isEmpty {
                    Picker(field.title, selection: text) {
                        ForEach(choices.contains(current) ? choices : choices + [current], id: \.self) { Text(title($0)) }
                    }
                    .labelsHidden()
                } else {
                    TextField(field.title, text: text).labelsHidden().textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    private var choices: [String] { options.isEmpty ? field.choices ?? [] : options.map(\.value) }
    private func title(_ value: String) -> String { options.first { $0.value == value }?.title ?? field.display(value) }
}
