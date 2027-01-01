import SwiftUI
import FairleadKit

/// Shows and edits the selected item, and where each value comes from.
struct PropertiesPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let item = model.selectedItem {
            VStack(spacing: 0) {
                HStack {
                    Text(item.name).font(.app(.headline)).lineLimit(1)
                    Spacer()
                    IconButton("Edit (⌘E)", "pencil") { model.editing = item }
                }
                .padding(.leading, 16).padding(.trailing, 8)
                ScrollView { rows(item).padding(.horizontal, 16).padding(.bottom, 10) }
                    .scrollBounceBehavior(.basedOnSize)
                if !model.library.pendingReview(for: item.id).isEmpty {
                    Button { model.editing = item } label: {
                        Label("Some settings are off until you check them", systemImage: "exclamationmark.triangle.fill")
                            .font(.app(.callout)).foregroundStyle(Color.caution).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 6)
                }
                if let identity = model.trustedIdentity(of: item) {
                    Divider()
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(identity.title).foregroundStyle(.secondary)
                            Text(identity.fingerprint).monospaced().lineLimit(1).truncationMode(.middle).help(identity.fingerprint)
                        }
                        Spacer(minLength: 0)
                        Button("Forget…") { model.forgetting = item }.controlSize(.small)
                    }
                    .font(.app(.callout)).padding(.horizontal, 16).padding(.vertical, 8)
                }
            }
            .id(item.id) // a half-typed value must not carry over to the next item
        } else {
            Text("Select a connection to see its properties.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
        }
    }

    private func rows(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Row("Name") { CommitField("Name", item.name) { text in change(item) { $0.name = text } } }
            if !item.isFolder {
                Row("IP or host") { CommitField("Host", item.host) { text in change(item) { $0.host = text } } }
                Row("Port") { CommitField("Port", String(item.port)) { text in change(item) { $0.port = UInt16(text) ?? 0 } } }
            }
            ForEach(fieldsFor(kind: item.kind), id: \.self) { inheritable($0, item) }
            if item.isUnencrypted {
                Row("Security", warning: true) { Text("Not encrypted").foregroundStyle(Color.caution) }
            }
            if item.kind == .rdp {
                Row("NLA", warning: !item.nlaRequired) {
                    Picker("NLA", selection: Binding(get: { item.nlaRequired }, set: { on in change(item) { $0.nlaRequired = on } })) {
                        Text("Required").tag(true)
                        Text("Off (exception)").tag(false)
                    }
                }
                Row("TLS", warning: item.minTls == .tls10) {
                    Picker("Minimum TLS", selection: Binding(get: { item.minTls }, set: { tls in change(item) { $0.minTls = tls } })) {
                        ForEach(MinTls.all, id: \.self) { Text($0.title) }
                    }
                }
            }
        }
        .font(.app(.callout)).controlSize(.small).pickerStyle(.menu).labelsHidden()
    }

    @discardableResult
    private func change(_ item: Item, _ edit: (inout Item) -> Void) -> Bool {
        var copy = model.library[item.id] ?? item
        edit(&copy)
        return model.attempt("Couldn't save the change") { try model.library.save(copy) }
    }

    private func inheritable(_ field: Field, _ item: Item) -> some View {
        let value = model.library.resolve(field, for: item.id)
        let isOwn = value.sourceId == item.id
        let origin = value.sourceId.flatMap { model.library[$0]?.name }.map { "Inherited from \($0)" } ?? "App default"
        return Row(field.title) {
            HStack(spacing: 4) {
                if field == .password {
                    Text(field.display(value.value)).lineLimit(1)
                    Spacer(minLength: 0)
                    Button { model.editing = item } label: {
                        Image(systemName: isOwn ? "pencil.circle" : "link").foregroundStyle(isOwn ? Color.secondary : .accentTeal)
                            .frame(width: 20, height: 18).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help((isOwn ? "Set here" : origin) + ". Click to change the password.")
                    .accessibilityLabel("Change password")
                } else if !isOwn {
                    Text(value.value.isEmpty ? "Not set" : field.display(value.value)).lineLimit(1).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                } else if let choices = field.choices {
                    Picker(field.title, selection: Binding(get: { value.value }, set: { set(field, $0, item) })) {
                        ForEach(choices.contains(value.value) ? choices : choices + [value.value], id: \.self) { Text(field.display($0)) }
                    }
                } else {
                    CommitField(field.title, value.value) { set(field, $0, item) }
                }
                if field != .password {
                    Button { set(field, isOwn ? nil : value.value, item) } label: {
                        Image(systemName: isOwn ? "pencil.circle" : "link").foregroundStyle(isOwn ? Color.secondary : .accentTeal)
                            .frame(width: 20, height: 18).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(isOwn ? "Set here. Click to inherit instead." : "\(origin). Click to set it here.")
                    .accessibilityLabel(isOwn ? "Inherit \(field.title)" : "\(origin). Set \(field.title) here")
                }
            }
        }
    }

    @discardableResult
    private func set(_ field: Field, _ value: String?, _ item: Item) -> Bool {
        model.attempt("Couldn't save the change") { try model.library.set(field, to: value, for: item.id) }
    }
}

private struct Row<Content: View>: View {
    let title: String, warning: Bool
    @ViewBuilder let content: Content

    init(_ title: String, warning: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title; self.warning = warning; self.content = content()
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(warning ? Color.caution : .secondary).frame(width: 74, alignment: .leading)
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: 22)
    }
}

/// A text field that saves on Return or when it loses focus, and goes back to
/// the saved value if the change is refused.
private struct CommitField: View {
    let title: String, saved: String, commit: (String) -> Bool
    @ViewState private var text: String
    @FocusState private var focused: Bool

    init(_ title: String, _ saved: String, commit: @escaping (String) -> Bool) {
        self.title = title; self.saved = saved; self.commit = commit
        _text = ViewState(initialValue: saved)
    }

    var body: some View {
        TextField(title, text: $text)
            .textFieldStyle(.plain).focused($focused)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(.primary.opacity(focused ? 0.12 : 0.06), in: .rect(cornerRadius: 6))
            .onSubmit(save)
            .onChange(of: focused) { _, now in if !now { save() } }
            .onChange(of: saved) { _, new in text = new }
            .onExitCommand { text = saved; focused = false }
    }

    private func save() {
        if text != saved, !commit(text) { text = saved }
    }
}
