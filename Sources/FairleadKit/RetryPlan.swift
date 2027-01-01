import Foundation

/// How a dropped session comes back: tries again for a limited time, then stops.
public struct RetryPlan: Equatable, Sendable {
    /// Why the session dropped, for the user.
    public private(set) var reason: String
    public let deadline: Date
    public private(set) var attempts = 0
    private var endedWhileSigningIn = 0
    /// When the session came back. Only a session that lasts gets a new full minute the
    /// next time, or a server that drops everyone at once would be tried for ever.
    private var backSince: Date?
    private static let lasting: TimeInterval = 30

    public static let passwordAdvice = "The server ended the connection while signing in, twice. Check the password before you reconnect: more tries could lock the account."

    /// `nil` if trying again is switched off.
    public init?(reason: String, seconds: Int, now: Date = .now) {
        guard seconds > 0 else { return nil }
        self.reason = reason
        deadline = now.addingTimeInterval(Double(seconds))
    }

    /// Whole seconds until it gives up, never negative.
    public func remaining(at now: Date = .now) -> Int { max(0, Int(deadline.timeIntervalSince(now).rounded(.up))) }
    public func isOver(at now: Date = .now) -> Bool { now >= deadline }

    /// Notes that a try ended after the password was sent but before the session was there.
    /// Some servers just hang up on a wrong password, and many tries could lock the account,
    /// so the second time is the last. Returns whether to stop.
    public mutating func stopsAfterPassword() -> Bool {
        endedWhileSigningIn += 1
        return endedWhileSigningIn >= 2
    }

    public mutating func isBack(at now: Date = .now) { backSince = now }

    /// This plan for a session that dropped again soon after it came back, or `nil` if it
    /// had lasted, so that a new plan is right.
    public func continued(reason: String, at now: Date = .now) -> RetryPlan? {
        guard let backSince, now.timeIntervalSince(backSince) < Self.lasting else { return nil }
        var plan = self
        plan.reason = reason
        plan.backSince = nil
        return plan
    }

    /// Counts an attempt and says how long to wait before it. Quick at first, since most
    /// drops are short, then every few seconds. `nil` when there is no time left.
    public mutating func next(at now: Date = .now) -> Duration? {
        guard !isOver(at: now) else { return nil }
        let wait = [0.5, 1, 2, 3][min(attempts, 3)]
        attempts += 1
        return .seconds(min(wait, max(0, deadline.timeIntervalSince(now))))
    }
}
