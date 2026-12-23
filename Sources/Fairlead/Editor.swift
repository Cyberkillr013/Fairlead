import SwiftUI
import FairleadKit

/// Adds or edits a connection or folder.
struct Editor: View {
    enum Page: String, CaseIterable { case connection = "Connection", session = "Session", security = "Security" }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @ViewState private var item: Item
    @ViewState private var page = Page.connection
    @ViewState private var inheritsPassword: Bool
    @ViewState private var password = ""
    @ViewState private var removesPassword = false
    @ViewState private var port: String
    @ViewState private var problem = ""
    private let original: Item

    init(_ item: Item) {
        original = item
        _item = ViewState(initialValue: item)
        _inheritsPassword = ViewState(initialValue: item.own[.password] == nil)
        _port = ViewState(initialValue: String(item.port))
    }

    private var isNew: Bool { original.id.isEmpty }
    private var hasSavedPassword: Bool { original.own[.password] == PasswordMode.saved && !removesPassword }

    var body: some View {
        VStack(spacing: 0) {
            Text((isNew ? "New " : "Edit ") + (item.isFolder ? "Folder" : "Connection"))
                .font(.title2.bold()).frame(maxWidth: .infinity, alignment: .leading)
                .padding([.horizontal, .top], 22).padding(.bottom, 10)
            if !item.isFolder {
                Picker("Page", selection: $page) { ForEach(Page.allCases, id: \.self) { Text($0.rawValue) } }
                    .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible).padding(.horizontal, 22)
            }
            Form {
                switch page {
                case .connection: general; signIn; if item.isFolder { session }
                case .session: session
                case .security: security
                }
            }
            .formStyle(.grouped).scrollContentBackground(.hidden).frame(height: 400)
            HStack {
                Text(problem).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .controlSize(.large).padding(.horizontal, 22).padding(.bottom, 20)
        }
        .frame(width: 520)
        .tint(.accentFill)
    }

    // MARK: Pages

    @ViewBuilder private var general: some View {
        Section {
            TextField("Name", text: $item.name)
            Picker("Folder", selection: $item.parent) {
                Text("Top level").tag(String?.none)
                ForEach(folders) { Text(path(of: $0)).tag(Optional($0.id)) }
            }
            if !item.isFolder {
                Picker("Protocol", selection: $item.kind) {
                    Text("RDP").tag(ItemKind.rdp)
                    Text("SSH").tag(ItemKind.ssh)
                }
                .onChange(of: item.kind) { old, new in
                    if port == String(old.defaultPort) { port = String(new.defaultPort) }
                }
                TextField("Host", text: $item.host, prompt: Text("server.corp.example"))
                TextField("Port", text: $port)
            }
        }
    }

    private var signIn: some View {
        Section {
            ForEach(fieldsFor(kind: item.kind).filter { $0 == .username || $0 == .domain }, id: \.self) { field in
                InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field))
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Inherit password", isOn: $inheritsPassword)
                if inheritsPassword {
                    Text("\(Field.password.display(inherited(.password).value)), \(source(.password))")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    SecureField("Password", text: $password,
                                prompt: Text(hasSavedPassword ? "Saved in Keychain, type to replace" : "Leave empty to be asked each time"))
                    if hasSavedPassword { Button("Remove Saved Password") { removesPassword = true }.controlSize(.small) }
                }
            }
        } header: { Text("Sign-in") } footer: {
            Text("Passwords are kept only in your macOS Keychain, never in the connection file.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var session: some View {
        let fields = fieldsFor(kind: item.kind).filter { $0 == .clipboard || $0 == .resolution }
        Section {
            ForEach(fields, id: \.self) { field in
                InheritableRow(field: field, value: own(field), inherited: inherited(field), source: source(field))
            }
            if fields.isEmpty { Text("SSH has no session settings yet.").foregroundStyle(.secondary) }
        } header: { if item.isFolder { Text("RDP sessions") } }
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
        let hadOwn = original.own[.password] != nil
        let change: PasswordChange = inheritsPassword ? (hadOwn ? .inherit : .unchanged)
            : !password.isEmpty ? .set(password)
            : hasSavedPassword ? .unchanged : .ask
        do {
            model.selection = try model.library.save(item, password: change)
            password = ""
            dismiss()
        } catch { problem = userMessage(error) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Inherit \(field.title.lowercased())", isOn: Binding(
                get: { value == nil }, set: { value = $0 ? nil : inherited.value }))
            if let current = value {
                let text = Binding(get: { current }, set: { value = $0 })
                if let choices = field.choices {
                    Picker(field.title, selection: text) {
                        ForEach(choices.contains(current) ? choices : choices + [current], id: \.self) { Text(field.display($0)) }
                    }
                } else {
                    TextField(field.title, text: text)
                }
            } else {
                Text("\(inherited.value.isEmpty ? "Not set" : field.display(inherited.value)), \(source)")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
