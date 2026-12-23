import SwiftUI

struct SettingsView: View {
    let model: AppModel?

    var body: some View {
        TabView {
            Tab("Appearance", systemImage: "paintbrush") { AppearanceSettingsView() }
            if let model { Tab("Backup", systemImage: "clock.arrow.circlepath") { BackupSettingsView(model: model) } }
        }
        .frame(width: 500, height: 430)
    }
}

struct AppearanceSettingsView: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage(GlassTint.key) private var tint = GlassTint.standard

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) {
                Text("System").tag(Appearance.system)
                Text("Light").tag(Appearance.light)
                Text("Dark").tag(Appearance.dark)
            }
            Slider(value: $tint, in: 0...0.9) {
                Text("Window tint")
                Text("More tint makes text easier to read over a busy desktop.")
            } minimumValueLabel: { Text("Clear") } maximumValueLabel: { Text("Tinted") }
        }
        .formStyle(.grouped)
    }
}
