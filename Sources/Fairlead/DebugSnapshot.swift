#if DEBUG
import AppKit

/// Debug builds only: `Fairlead --snapshot <folder>` draws the app's own window to
/// PNG files and quits, to check layout. Glass is composited by macOS outside the
/// app, so it does not appear in these images.
@MainActor
enum DebugSnapshot {
    static func runIfRequested(_ model: AppModel) async {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), args.indices.contains(i + 1) else { return }
        let folder = URL(fileURLWithPath: args[i + 1])
        try? await Task.sleep(for: .seconds(2))
        for (name, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            NSApp.appearance = NSAppearance(named: look)
            try? await Task.sleep(for: .seconds(1))
            capture(to: folder.appendingPathComponent("\(name).png"))
        }
        model.sidebarVisible = false
        try? await Task.sleep(for: .seconds(1))
        capture(to: folder.appendingPathComponent("no-sidebar.png"))
        exit(0)
    }

    private static func capture(to url: URL) {
        guard let view = NSApp.windows.first(where: \.isVisible)?.contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
