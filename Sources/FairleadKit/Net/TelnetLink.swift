import Foundation

/// A Telnet connection that reports on the main actor, in order.
///
/// The connection's thread waits for each report. So a server that sends faster than
/// the terminal can draw is slowed down instead of filling the memory.
@MainActor
public final class TelnetLink {
    public enum Event: Sendable {
        case connected
        case received(Data)
        /// The server seems to ask for this. Only a guess from its text.
        case asked(TelnetPrompt)
        /// The last event. Without a problem, the server ended the session properly.
        case closed(problem: String?)
    }

    private final class Reporter: TelnetEvents {
        @MainActor weak var link: TelnetLink?
        init() {}

        private func report(_ event: Event) {
            DispatchQueue.main.sync { MainActor.assumeIsolated { link?.onEvent(event) } }
        }
        func connected() { report(.connected) }
        func received(data: Data) { report(.received(data)) }
        func asked(prompt: TelnetPrompt) { report(.asked(prompt)) }
        func closed(problem: String?) { report(.closed(problem: problem)) }
    }

    private let connection: TelnetConnection, reporter = Reporter()
    private let onEvent: (Event) -> Void

    public init(to endpoint: Endpoint, columns: UInt16, rows: UInt16, onEvent: @escaping (Event) -> Void) {
        self.onEvent = onEvent
        connection = TelnetConnection.open(to: endpoint, columns: columns, rows: rows, events: reporter)
        // Reports need the main thread, so none can come before this.
        reporter.link = self
    }

    /// Returns what the terminal should show for these keys.
    public func typed(_ data: Data) -> Data { connection.typed(data: data) }
    /// Sends a line that isn't shown. It isn't encrypted.
    public func answer(_ text: String) { connection.answer(text: text) }
    public func resize(columns: UInt16, rows: UInt16) { connection.resize(columns: columns, rows: rows) }

    /// No event comes after this.
    public func close() {
        reporter.link = nil
        connection.close()
    }
}
