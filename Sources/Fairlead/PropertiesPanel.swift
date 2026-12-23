import SwiftUI
import FairleadModel

/// Shows the selected item and where each value comes from. Editing arrives in milestone 2.
struct PropertiesPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let id = model.selection, let item = model.catalog[id] {
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    Text(item.name).font(.headline).padding(.bottom, 2)
                    if item.kind != .folder {
                        row("Protocol", item.kind == .rdp ? "RDP" : "SSH")
                        row("Host", item.host)
                        row("Port", String(item.port))
                    }
                    ForEach(Field.applying(to: item.kind), id: \.self) { field in
                        inherited(field, model.catalog.resolve(field, for: id))
                    }
                    if item.kind == .rdp {
                        row("NLA", item.requiresNLA ? "Required" : "Off (exception)", warning: !item.requiresNLA)
                        row("TLS", "1.2 or later")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
        } else {
            Text("Select a connection to see its properties.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding()
        }
    }

    private func inherited(_ field: Field, _ value: Resolved) -> some View {
        let origin: String? = switch value.source {
        case .own: nil
        case .folder(let name): "Inherited from \(name)"
        case .appDefault: "App default"
        }
        return row(field.title, value.value.isEmpty ? "Not set" : value.value, origin: origin)
    }

    private func row(_ title: String, _ value: String, origin: String? = nil, warning: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
            if warning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true) }
            Text(value).fontWeight(.medium).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Spacer(minLength: 0)
            if let origin {
                Image(systemName: "link").foregroundStyle(Color.accentTeal).help(origin).accessibilityLabel(origin)
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
