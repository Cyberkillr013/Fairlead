import SwiftUI
import FairleadKit

struct MainView: View {
    @Environment(AppModel.self) fileprivate var model
    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isNarrow = false
    @AppStorage("sidebarWidth") private var sidebarWidth = 280.0
    @AppStorage("propertiesHeight") private var propertiesHeight = 290.0

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            if model.sidebarVisible {
                sidebar.frame(width: sidebarWidth).transition(.move(edge: .leading).combined(with: .opacity))
                ResizeHandle(axis: .horizontal, value: $sidebarWidth, range: 220...440)
            }
            VStack(spacing: Metrics.gap) {
                ToolbarRow()
                if let version = model.updates.available { UpdateBar(version: version, updates: model.updates) }
                SessionArea()
                if model.showsLog { LogPanel().transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
            if model.showsStudio, !isNarrow {
                StudioPanel().controlGlass(.rect(cornerRadius: Metrics.panelRadius)).padding(.leading, Metrics.gap)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        // In a narrow window it lies over the session, which would get too small beside it.
        .overlay(alignment: .trailing) {
            if model.showsStudio, isNarrow {
                StudioPanel().background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: Metrics.panelRadius)).shadow(radius: 20)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 1100 } action: { isNarrow = $0 }
        .appFont()
        .padding(Metrics.gap)
        .background { FrostedBackdrop() }
        .onChange(of: colorScheme, initial: true) { Style.shared.isDark = colorScheme == .dark }
        .background { TransparentWindow() }
        .ignoresSafeArea()
        .tint(.accentTeal)
        .sheet(item: $model.editing) { Editor($0) }
        .sheet(isPresented: $model.showsBackups) { BackupsView() }
        .sheet(isPresented: $model.showsImport) { ImportView() }
        .modifier(ConfirmClosingAlert(model: model))
        .sheet(item: $model.forgetting) { ForgetKeyDialog(item: $0) }
        .sheet(item: Binding(get: { model.hostKeyRequest }, set: { _ in })) {
            HostKeyDialog(session: $0.asker)
        }
        .sheet(item: Binding(get: { model.certificateRequest }, set: { _ in })) { CertificateDialog(session: $0.asker) }
        .alert("Delete “\(model.deleting?.name ?? "")”?", isPresented: Binding(
            get: { model.deleting != nil }, set: { if !$0 { model.deleting = nil } }), presenting: model.deleting) { _ in
            Button("Delete", role: .destructive) { model.confirmDelete() }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            let inside = model.count(inside: item)
            Text((inside > 0 ? "This also deletes the \(inside == 1 ? "item" : "\(inside) items") inside it. " : "")
                 + "You can get it back from a backup. Saved passwords stay in the Keychain until the last backup that includes them is gone.")
        }
        .alert(model.notice?.title ?? "", isPresented: Binding(
            get: { model.notice != nil && model.editing == nil && !model.showsBackups }, set: { if !$0 { model.notice = nil } }), presenting: model.notice) { _ in
            Button("OK") {}
        } message: { Text($0.text) }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            SidebarHeader()
            ConnectionTree().overlay { if model.library.items.isEmpty { emptyTree } }
            ResizeHandle(axis: .vertical, value: $propertiesHeight, range: 160...460, inverted: true)
                .overlay { Divider() }
            PropertiesPanel().frame(height: propertiesHeight)
        }
        .clipShape(.rect(cornerRadius: Metrics.panelRadius))
        .controlGlass(.rect(cornerRadius: Metrics.panelRadius))
    }
}

extension MainView {
    fileprivate var emptyTree: some View {
        VStack(spacing: 10) {
            Text("No connections yet").font(.app(.headline))
            Button("New Connection…") { model.add(.rdp) }
            Button("Import from mRemoteNG…") { model.showsImport = true }
            Button("Add Examples") { model.addExamples() }
                .help("Adds fake servers so you can try things out")
        }
    }
}

struct SidebarHeader: View {
    @Environment(AppModel.self) private var model
    @FocusState private var searching: Bool

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 8) {
            HStack {
                Spacer()
                IconButton("Hide Sidebar", "sidebar.left") { model.toggleSidebar() }
            }
            .frame(height: 32)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search name or host", text: $model.query)
                    .textFieldStyle(.plain).focused($searching)
                    .onExitCommand { model.query = "" }
                if !model.query.isEmpty {
                    Button("Clear Search", systemImage: "xmark.circle.fill") { model.query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 11).frame(height: 30)
            .background(.primary.opacity(0.09), in: .capsule) // a fill, not glass on glass
            Picker("Show", selection: $model.favoritesOnly) {
                Text("All").tag(false)
                Text("Favorites").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().buttonSizing(.flexible)
        }
        .padding(.horizontal, 12).padding(.top, 10).padding(.bottom, 6)
        .onChange(of: model.focusRequest) { _, request in
            guard request == .search else { return }
            model.sidebarVisible = true
            searching = true
            model.focusRequest = nil
        }
    }
}

struct ToolbarRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Not in a GlassEffectContainer: that draws the glass over the buttons and text.
        HStack(spacing: 10) {
            if !model.sidebarVisible {
                IconButton("Show Sidebar", "sidebar.left") { model.toggleSidebar() }
                    .padding(3)
                    .padding(.leading, 72) // the glass also carries the window buttons
                    .controlGlass()
            }
            HStack(spacing: 0) {
                IconButton("New Connection (⌘N)", "plus") { model.add(.rdp) }
                IconButton("New Folder (⇧⌘N)", "folder.badge.plus") { model.add(.folder) }
                IconButton("Import from mRemoteNG (⇧⌘I)", "square.and.arrow.down") { model.showsImport = true }
            }
            .padding(3).controlGlass()
            Spacer(minLength: 0)
            QuickConnectBar().frame(maxWidth: 480)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                IconButton(model.layout.isSplit ? "Merge Panes" : "Split Side by Side", "rectangle.split.2x1") { model.toggleSplit() }
                    .disabled(!model.layout.canSplit)
                IconButton(model.showsStudio ? "Close the Studio" : "Customize Fairlead", "paintbrush") { model.toggleStudio() }
                IconButton("Reconnect (⌘R)", "arrow.clockwise") { model.reconnectActive() }
                        .disabled(!model.canReconnect)
                IconButton("Disconnect", "power") { model.closeActive() }
                    .disabled(model.layout.activeTab == nil)
            }
            .padding(3).controlGlass()
        }
        .frame(height: 38)
    }
}

struct QuickConnectBar: View {
    @Environment(AppModel.self) private var model
    @ViewState private var text = ""
    @ViewState private var kind = Setting.quickConnectKind.value.kind
    @AppStorage(Setting.quickConnectKind) private var usualKind
    @ViewState private var invalid = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Picker("Protocol", selection: $kind) {
                ForEach(connectionKinds(), id: \.self) { Text($0.title) }
            }
            .labelsHidden().buttonStyle(.borderless).fixedSize()
            TextField("Quick connect: IP or name (⌘K)", text: $text)
                .textFieldStyle(.plain).focused($focused).onSubmit(go)
                .onChange(of: text) { invalid = false }
            Button("Connect", action: go).buttonStyle(.bordered).buttonBorderShape(.capsule).disabled(text.isEmpty)
        }
        .padding(.leading, 10).padding(.trailing, 5).frame(height: 36)
        .controlGlass()
        .popover(isPresented: $invalid, arrowEdge: .bottom) {
            Text("That isn't a valid host name or address.").padding(12)
        }
        .onChange(of: usualKind) { kind = usualKind.kind }
        .onChange(of: model.focusRequest) { _, request in
            guard request == .quickConnect else { return }
            focused = true
            model.focusRequest = nil
        }
    }

    private func go() {
        if model.quickConnect(text, kind: kind) { text = "" } else { invalid = true }
    }
}

struct IconButton: View {
    let title: String, symbol: String, action: () -> Void
    @ViewState private var hovering = false
    @Environment(\.isEnabled) private var enabled

    init(_ title: String, _ symbol: String, action: @escaping () -> Void) {
        self.title = title; self.symbol = symbol; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium))
                .frame(width: 34, height: 30)
                .background(.primary.opacity(hovering && enabled ? 0.1 : 0), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.4)
        .onHover { hovering = $0 }
        .help(title).accessibilityLabel(title)
    }
}

/// An invisible strip that resizes what is next to it.
struct ResizeHandle: View {
    let axis: Axis
    @Binding var value: Double
    let range: ClosedRange<Double>
    var inverted = false
    @ViewState private var start: Double?

    var body: some View {
        Color.clear
            .frame(width: axis == .horizontal ? Metrics.gap : nil, height: axis == .vertical ? Metrics.gap : nil)
            .contentShape(.rect)
            .pointerStyle(axis == .horizontal ? .columnResize : .rowResize)
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { drag in
                    let from = start ?? value
                    start = from
                    let delta = axis == .horizontal ? drag.translation.width : drag.translation.height
                    value = min(max(from + (inverted ? -delta : delta), range.lowerBound), range.upperBound)
                }
                .onEnded { _ in start = nil })
            .accessibilityHidden(true)
    }
}
