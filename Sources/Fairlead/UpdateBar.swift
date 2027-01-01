import SwiftUI
import FairleadKit

extension Updates {
    static func ofThisApp() -> Updates {
        #if DEBUG
        if DebugSnapshot.isRequested { return DebugSnapshot.updates }
        #endif
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return Updates(current: version.flatMap(AppVersion.init), latest: Releases.latestVersion)
    }
}

extension AppModel {
    /// From the menu. A newer version shows up in the bar, anything else in a message.
    func lookForUpdate() async {
        switch await updates.lookNow() {
        case .new: break
        case .newest(let version): notice = Notice(title: "You have the newest version", text: "Fairlead \(version)")
        case .failed(let why): notice = Notice(title: "Couldn't look for a new version", text: why)
        }
    }
}

/// Says that there is a newer version, without getting in the way.
struct UpdateBar: View {
    let version: AppVersion, updates: Updates
    @Environment(\.openURL) private var openURL

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentTeal).accessibilityHidden(true)
            Text("Fairlead \(version.description) is available").fontWeight(.medium).lineLimit(1)
            if let current = updates.current { Text("You have \(current.description)").foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: 8)
            Button("What's New") { openURL(Releases.whatsNew) }.fixedSize()
            Button("Download") { openURL(Releases.download) }.buttonStyle(.borderedProminent).tint(.accentFill).fixedSize()
            Button("Don't Show Again for This Version", systemImage: "xmark") { updates.dismiss() }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 4)
                .help("Don't show again for this version")
        }
        .buttonBorderShape(.capsule).font(.app(.callout))
        .padding(.leading, 14).padding(.trailing, 8).frame(height: 38)
        .controlGlass()
    }
}
