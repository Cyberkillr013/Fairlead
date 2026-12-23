import Foundation

/// How a dropped session comes back: tries again for a limited time, then stops.
public struct RetryPlan: Equatable, Sendable {
    /// Why the session dropped, for the user.
    public let reason: String
    public let deadline: Date
    public private(set) var attempts = 0

    /// `nil` if trying again is switched off.
    public init?(reason: String, seconds: Int, now: Date = .now) {
        guard seconds > 0 else { return nil }
        self.reason = reason
        deadline = now.addingTimeInterval(Double(seconds))
    }

    /// Whole seconds until it gives up, never negative.
    public func remaining(at now: Date = .now) -> Int { max(0, Int(deadline.timeIntervalSince(now).rounded(.up))) }
    public func isOver(at now: Date = .now) -> Bool { now >= deadline }

    /// Counts an attempt and says how long to wait before it. Quick at first, since most
    /// drops are short, then every few seconds. `nil` when there is no time left.
    public mutating func next(at now: Date = .now) -> Duration? {
        guard !isOver(at: now) else { return nil }
        let wait = [0.5, 1, 2, 3][min(attempts, 3)]
        attempts += 1
        return .seconds(min(wait, max(0, deadline.timeIntervalSince(now))))
    }
}
