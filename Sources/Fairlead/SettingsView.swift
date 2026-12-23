import SwiftUI

struct SettingsView: View {
    @AppStorage("appearance") private var appearance = Appearance.system
    @AppStorage(GlassTint.key) private var tint = GlassTint.standard

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) {
                Text("System").tag(Appearance.system)
                Text("Light").tag(Appearance.light)
                Text("Dark").tag(Appearance.dark)
            }
            Slider(value: $tint, in: 0...0.8) {
                Text("Window glass")
            } minimumValueLabel: { Text("Clear") } maximumValueLabel: { Text("Tinted") }
            Text("More tint makes text easier to read over a busy desktop.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 210)
    }
}
