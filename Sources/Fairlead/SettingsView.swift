import SwiftUI
import FairleadKit

struct SettingsView: View {
    enum Page: String, CaseIterable { case general, tabs, connections, terminal, tools, appearance, log, backup }

    let model: AppModel?
    @ViewState private var page: Page

    init(model: AppModel?, page: Page = .general) { self.model = model; _page = ViewState(initialValue: page) }

    var body: some View {
        TabView(selection: $page) {
            Tab("General", systemImage: "gearshape", value: Page.general) { GeneralSettingsView() }
            Tab("Tabs", systemImage: "rectangle.topthird.inset.filled", value: Page.tabs) { TabSettingsView() }
            if let model {
                Tab("Connections", systemImage: "network", value: Page.connections) { ConnectionSettingsView(signIn: model.signIn) }
            }
            Tab("Terminal", systemImage: "terminal", value: Page.terminal) { TerminalSettingsView(model: model) }
            if let model {
                Tab("Tools", systemImage: "wrench.and.screwdriver", value: Page.tools) { ToolSettingsView(model: model) }
            }
            Tab("Appearance", systemImage: "paintbrush", value: Page.appearance) { AppearanceSettingsView(model: model) }
            if let model {
                Tab("Log", systemImage: "list.bullet.rectangle", value: Page.log) { LogSettingsView(log: model.log) }
                Tab("Backup", systemImage: "clock.arrow.circlepath", value: Page.backup) { BackupSettingsView(model: model) }
            }
        }
        .frame(width: 660, height: 500)
    }
}

struct AppearanceSettingsView: View {
    let model: AppModel?

    var body: some View {
        Form {
            Picker("Appearance", selection: Style.shared.binding(\.appearance)) {
                Text("System").tag(Appearance.system)
                Text("Light").tag(Appearance.light)
                Text("Dark").tag(Appearance.dark)
            }
            Slider(value: Style.shared.binding(\.windowTint, "windowTint"), in: 0...0.9) {
                Text("Window tint")
                Text("More tint makes text easier to read over a busy desktop.")
            } minimumValueLabel: { Text("Clear") } maximumValueLabel: { Text("Tinted") }
            LabeledContent {
                CustomizeButton(model: model)
            } label: {
                Text("Themes, colors and fonts")
                Text("In the Studio, next to your sessions, so you see every change right away.")
            }
        }
        .formStyle(.grouped)
    }
}
