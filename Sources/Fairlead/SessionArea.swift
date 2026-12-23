import SwiftUI
import FairleadKit

struct SessionArea: View {
    @Environment(AppModel.self) private var model
    @AppStorage("splitFraction") private var fraction = 0.5

    var body: some View {
        GeometryReader { space in
            let width = space.size.width
            let left = Binding<Double>(get: { (width - Metrics.gap) * fraction },
                                       set: { fraction = min(max($0 / max(width - Metrics.gap, 1), 0.2), 0.8) })
            HStack(spacing: 0) {
                SessionPane(index: 0).frame(width: model.layout.isSplit ? left.wrappedValue : width)
                if model.layout.isSplit {
                    ResizeHandle(axis: .horizontal, value: left, range: 0...max(width, 1))
                    SessionPane(index: 1)
                }
            }
        }
    }
}

struct SessionPane: View {
    let index: Int
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.layout.panes.indices.contains(index) {
            let pane = model.layout.panes[index]
            VStack(spacing: 6) {
                if !pane.tabs.isEmpty { tabStrip(pane) }
                Group {
                    if let id = pane.active, let item = model.sessionItem(id) {
                        if let gate = model.tools.gate(id) {
                            ToolGateView(item: item, gate: gate)
                        } else if let session = model.ssh[id] {
                            SSHSessionView(session: session)
                        } else {
                            DemoSession(item: item)
                        }
                    } else {
                        ContentUnavailableView("No Open Sessions", systemImage: "display",
                                               description: Text("Double-click a connection, or type a host in Quick connect."))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // Session content is always opaque: glass stays on the controls.
                .clipShape(.rect(cornerRadius: Metrics.panelRadius))
            }
            .simultaneousGesture(TapGesture().onEnded { model.layout.focus(index) })
        }
    }

    private func tabStrip(_ pane: SessionLayout.Pane) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(pane.tabs, id: \.self) { id in
                    if let item = model.sessionItem(id) {
                        SessionTab(item: item, active: id == pane.active)
                    }
                }
            }
            .padding(3)
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading).frame(height: 36)
        .clipShape(.capsule)
        .controlGlass()
    }
}

struct SessionTab: View {
    let item: Item, active: Bool
    @Environment(AppModel.self) private var model
    @AppStorage(Setting.tabsShowProtocol) private var showsProtocol
    @AppStorage(Setting.tabsShowUsername) private var showsUsername
    @AppStorage(Setting.marksQuickConnectTabs) private var marksQuick
    @AppStorage(Setting.doubleClickClosesTab) private var doubleClickCloses

    var body: some View {
        HStack(spacing: 4) {
            if let color = Color(hex: model.library.resolve(.tabColor, for: item.id).value) {
                Circle().fill(color).frame(width: 9, height: 9).overlay { Circle().stroke(.primary.opacity(0.3)) }
                    .padding(.leading, 10).padding(.trailing, -8).accessibilityHidden(true)
            }
            if marksQuick, model.isQuick(item.id) {
                Image(systemName: "bolt.fill").font(.system(size: 9)).padding(.leading, 10).padding(.trailing, -8)
                    .help("Quick connect, not saved").accessibilityLabel("Quick connect")
            }
            Button { model.layout.open(item.id); model.trackActiveSession() } label: {
                Label(model.tabTitle(item, showsProtocol: showsProtocol, showsUsername: showsUsername), systemImage: item.kind == .rdp ? "display" : "terminal")
                    .fontWeight(active ? .semibold : .regular).lineLimit(1)
                    .padding(.leading, 12).frame(height: 30).contentShape(.rect)
            }
            .accessibilityAddTraits(active ? .isSelected : [])
            .simultaneousGesture(TapGesture(count: 2).onEnded { if doubleClickCloses { model.requestClose(item.id) } })
            Button("Close \(item.name)", systemImage: "xmark") { model.requestClose(item.id) }
                .labelStyle(.iconOnly).font(.system(size: 9, weight: .bold))
                .frame(width: 24, height: 24).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
        .foregroundStyle(active ? .primary : .secondary)
        .background { if active { Capsule().fill(Color.raised).shadow(color: .black.opacity(0.15), radius: 2, y: 1) } }
        .contextMenu {
            Button("Move to Other Side") { withAnimation(.snappy) { model.layout.moveToOtherPane(item.id) } }
                .disabled(!model.layout.canSplit)
            Button("Disconnect") { model.requestClose(item.id) }
        }
    }
}

/// Stand-in for a remote desktop, which arrives in milestone 6.
struct DemoSession: View {
    let item: Item

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(systemName: "display").font(.system(size: 44, weight: .light))
                Text(item.host).font(.title3.weight(.medium))
                Text("Remote desktop isn't built yet").opacity(0.75)
            }
            .foregroundStyle(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(red: 0.17, green: 0.29, blue: 0.39))
            HStack(spacing: 6) {
                Image(systemName: item.hasSecurityException ? "exclamationmark.triangle.fill" : "play.rectangle")
                Text(item.hasSecurityException ? "Demo, security exception" : "Demo, not connected")
                Spacer()
            }
            .font(.caption).foregroundStyle(item.hasSecurityException ? Color.orange : Color(white: 0.75))
            .padding(.horizontal, 16).frame(height: 30)
        }
        .background(Color(red: 0.05, green: 0.08, blue: 0.10))
    }
}
