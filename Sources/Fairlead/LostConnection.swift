import CoreImage
import SwiftUI
import FairleadKit

/// What a tab shows when its session drops: the last picture, blurred, with the reason
/// and a countdown while Fairlead tries to bring the session back.
struct LostConnection: View {
    /// The last thing the session showed, or `nil` if it never showed anything.
    let picture: NSImage?
    let title: String, reason: String
    /// While it is still trying.
    var plan: RetryPlan?
    let onReconnect: () -> Void, onStop: () -> Void
    @Environment(\.accessibilityReduceTransparency) private var plain

    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.08, blue: 0.10)
            if let picture, !plain {
                GeometryReader { space in
                    Image(nsImage: picture).resizable().frame(width: space.size.width, height: space.size.height)
                }
                .accessibilityHidden(true)
                Color.black.opacity(0.35)
            }
            card
        }
        .clipped()
    }

    private var card: some View {
        VStack(spacing: 12) {
            if plan != nil { ProgressView().controlSize(.large) } else { Image(systemName: "bolt.slash.fill").font(.system(size: 28)).accessibilityHidden(true) }
            Text(title).font(.title3.bold())
            if !reason.isEmpty {
                Text(verbatim: reason).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
            }
            if let plan {
                TimelineView(.periodic(from: .now, by: 1)) { time in
                    let left = plan.remaining(at: time.date)
                    Text("Trying again for \(left) second\(left == 1 ? "" : "s")").monospacedDigit().fontWeight(.medium)
                        .contentTransition(.numericText(countsDown: true))
                }
                .padding(.top, 2)
            }
            HStack {
                Button(plan == nil ? "Close" : "Stop", action: onStop)
                Button(plan == nil ? "Reconnect" : "Try Now", action: onReconnect).buttonStyle(.borderedProminent).tint(.accentFill)
            }
            .controlSize(.large).padding(.top, 4)
        }
        .foregroundStyle(.white).padding(26).frame(maxWidth: 420)
        .background(.black.opacity(0.62), in: .rect(cornerRadius: 22))
        .overlay { RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.14)) }
        .environment(\.colorScheme, .dark)
        .padding(20)
    }
}

/// The blur is part of the picture, so nothing readable of the session is kept.
func blurredPicture(_ image: CGImage) -> NSImage? {
    let source = CIImage(cgImage: image)
    let blurred = source.clampedToExtent().applyingGaussianBlur(sigma: Double(max(image.width, image.height)) / 48)
    return CIContext(options: [.cacheIntermediates: false]).createCGImage(blurred, from: source.extent)
        .map { NSImage(cgImage: $0, size: NSSize(width: image.width, height: image.height)) }
}
