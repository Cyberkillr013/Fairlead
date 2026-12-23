import SwiftUI
import FairleadKit

/// Files on their way to a remote desktop: collects them, offers them, pastes them there and
/// shows how far the server has read. Afterwards the server can't read them any more.
@MainActor @Observable
final class FileSending {
    enum State: Equatable {
        case idle
        case preparing
        /// Offered and pasted, but the server hasn't asked for anything yet.
        case waiting(String)
        /// The answer came too late to click by itself: something else may be there by now.
        case ready(String)
        case sending(String, part: Double)
        case done(String)
        case failed(String)
    }
    private(set) var state = State.idle
    var isBusy: Bool { switch state { case .preparing, .waiting, .ready, .sending: true; default: false } }

    /// The user has to press Command-V where the files should go.
    var awaitsPaste: Bool { if case .ready = state { true } else { false } }

    @ObservationIgnored private var dropped = ContinuousClock.now
    @ObservationIgnored private var offer: FileOffer?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var paste: (() -> Void)?
    @ObservationIgnored private weak var connection: RDPConnection?

    /// - Parameter paste: brings the files to the right place once the server knows of them.
    func send(_ urls: [URL], through connection: RDPConnection, paste: @escaping () -> Void) {
        cancel()
        state = .preparing
        self.connection = connection
        self.paste = paste
        dropped = .now
        work = Task {
            do {
                let collecting = Task.detached { try FileOffer(urls) }
                let offer = try await withTaskCancellationHandler { try await collecting.value } onCancel: { collecting.cancel() }
                guard !Task.isCancelled else { return offer.close() }
                self.offer = offer
                guard connection.offer(offer) else { return fail("This computer doesn't take files over the clipboard.") }
                // Answers normally come at once.
                try await Task.sleep(for: .seconds(10))
                if state == .preparing { fail("The remote computer didn't answer.") }
            } catch is CancellationError {} catch { fail(userMessage(error)) }
        }
    }

    /// The server's answer to the offer.
    func answered(_ accepted: Bool) {
        guard state == .preparing, let offer, let paste else { return }
        self.paste = nil
        guard accepted else { return fail("The remote computer refused the files.") }
        if dropped.duration(to: .now) < .seconds(2) {
            paste()
            state = .waiting(offer.title)
        } else { state = .ready(offer.title) }
        work?.cancel()
        work = Task { await follow(offer) }
    }

    private func follow(_ offer: FileOffer) async {
        var last: UInt64 = 0, quiet = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let now = offer.progress
            if now.bytes != last { last = now.bytes; quiet = .now }
            let still = quiet.duration(to: .now)
            if now.isDone, offer.totalBytes > 0 || still > .seconds(5) {
                state = .done(offer.skipped == 0 ? "Sent \(offer.title)" : "Sent \(offer.title), without \(offer.skipped) link\(offer.skipped == 1 ? "" : "s") or special files")
                // Windows may read the end of a file again.
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { finish(); state = .idle }
                return
            }
            if last > 0 { state = .sending(offer.title, part: Double(last) / Double(max(offer.totalBytes, 1))) }
            // Someone may first have to answer a question about replacing a file.
            if still > .seconds(last == 0 ? 60 : 300) {
                return fail(last == 0 ? "The remote computer didn't fetch the files. Open a folder there and drop them on it." : "The remote computer stopped fetching the files.")
            }
        }
    }

    private func fail(_ reason: String) {
        finish()
        state = .failed(reason)
        work = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { state = .idle }
        }
    }

    private func finish() {
        connection?.withdrawFiles()
        offer?.close()
        offer = nil
        paste = nil
    }

    func cancel() {
        work?.cancel()
        work = nil
        finish()
        state = .idle
    }
}

/// The small panel at the bottom of the desktop.
struct FileSendingView: View {
    let files: FileSending

    var body: some View {
        if files.state != .idle {
            HStack(spacing: 10) {
                switch files.state {
                case .idle: EmptyView()
                case .preparing: ProgressView().controlSize(.small); Text("Preparing the files…")
                case .waiting(let name): ProgressView().controlSize(.small); Text(verbatim: "Waiting for the remote computer to fetch \(name)")
                case .ready(let name):
                    Image(systemName: "doc.on.clipboard.fill")
                    Text(verbatim: "\(name) is ready. Click where it should go and press ⌘V.")
                case .sending(let name, let part):
                    ProgressView(value: min(part, 1)).frame(width: 110)
                    Text(verbatim: "Sending \(name)")
                    Text(min(part, 1), format: .percent.precision(.fractionLength(0))).monospacedDigit()
                case .done(let text): Image(systemName: "checkmark.circle.fill"); Text(verbatim: text)
                case .failed(let text): Image(systemName: "exclamationmark.triangle.fill"); Text(verbatim: text)
                }
                Button(files.isBusy ? "Cancel" : "Close") { files.cancel() }.controlSize(.small)
            }
            .lineLimit(2).truncationMode(.middle).font(.callout).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 9).frame(maxWidth: 560)
            .fixedSize(horizontal: false, vertical: true)
            .background(.black.opacity(0.78), in: .rect(cornerRadius: 14))
            .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)) }
            .environment(\.colorScheme, .dark).padding(14)
        }
    }
}
