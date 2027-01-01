import Foundation

/// A release's number, such as 0.2.1.
public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    private let parts: [Int]

    /// Takes "0.2.1" or "v0.2.1". Anything else isn't a release of Fairlead.
    public init?(_ text: String) {
        let numbers = (text.hasPrefix("v") ? text.dropFirst() : text[...]).split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3, numbers.allSatisfy({ (1...6).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        parts = numbers.compactMap { Int($0) }
    }

    public var description: String { parts.map(String.init).joined(separator: ".") }
    public static func < (a: AppVersion, b: AppVersion) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }
}

/// Looks for a newer Fairlead, once a day unless the user turned it off, and remembers
/// what it found. It never downloads or installs anything.
@MainActor @Observable
public final class Updates {
    public enum Answer: Equatable, Sendable { case new(AppVersion), newest(AppVersion), failed(String) }

    /// A newer version that the user hasn't dismissed.
    public private(set) var available: AppVersion?
    /// The running app's version, or `nil` for a program that isn't in an app bundle.
    public let current: AppVersion?

    private let store: UserDefaults
    private let latest: @Sendable () async throws -> AppVersion
    /// When GitHub answered last, the newest version it named, and the one the user doesn't want to hear about.
    static let lastLook = "updateLastLook", found = "updateFound", dismissed = "updateDismissed"

    /// - Parameter latest: asks for the newest version.
    public init(current: AppVersion?, store: UserDefaults = .standard, latest: @escaping @Sendable () async throws -> AppVersion) {
        self.current = current; self.store = store; self.latest = latest
        if Setting.looksForUpdates.value(in: store), let known = version(Self.found) { offer(known) }
    }

    /// Goes on until its task is cancelled.
    public func run() async {
        while !Task.isCancelled {
            await lookIfDue()
            try? await Task.sleep(for: .seconds(3600))
        }
    }

    func lookIfDue(at now: Date = .now) async {
        guard Setting.looksForUpdates.value(in: store), current != nil else { return }
        // A date in the future comes from a clock that was wrong.
        if let last = store.object(forKey: Self.lastLook) as? Date, last <= now, now.timeIntervalSince(last) < 86_400 { return }
        _ = await look(at: now)
    }

    /// Because the user asks, so it also shows a version they dismissed.
    public func lookNow() async -> Answer {
        store.removeObject(forKey: Self.dismissed)
        return await look(at: .now)
    }

    /// Not again for this version.
    public func dismiss() {
        if let available { store.set(available.description, forKey: Self.dismissed) }
        available = nil
    }

    private func look(at now: Date) async -> Answer {
        guard let current else { return .failed("This copy of Fairlead has no version number.") }
        do {
            let version = try await latest()
            store.set(now, forKey: Self.lastLook)
            store.set(version.description, forKey: Self.found)
            offer(version)
            return version > current ? .new(version) : .newest(current)
        } catch {
            // Without an answer, such as while offline, it tries again within the hour.
            if (error as? UpdateProblem)?.wasAnswered == true { store.set(now, forKey: Self.lastLook) }
            return .failed((error as? UpdateProblem)?.message ?? "GitHub can't be reached: \(error.localizedDescription)")
        }
    }

    private func offer(_ version: AppVersion) {
        guard let current, version > current else { return available = nil }
        if let no = self.version(Self.dismissed), version <= no { return available = nil }
        available = version
    }

    private func version(_ key: String) -> AppVersion? { store.string(forKey: key).flatMap(AppVersion.init) }
}

struct UpdateProblem: LocalizedError, Equatable {
    let message: String, wasAnswered: Bool
    var errorDescription: String? { message }
}

/// Fairlead's releases on GitHub. Only a version number is taken from the answer: every
/// address that the app opens is fixed here, so an answer can't lead anywhere else.
public enum Releases {
    public static let whatsNew = URL(string: "https://fairlead.wristvault.net/whats-new.html")!
    public static let download = URL(string: "https://fairlead.wristvault.net/download.html")!
    static let latest = URL(string: "https://api.github.com/repos/Cyberkillr013/Fairlead/releases/latest")!

    /// No cookies, nothing kept, and nothing in it about this Mac or its version of Fairlead.
    static var request: URLRequest {
        var request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Fairlead", forHTTPHeaderField: "User-Agent") // GitHub wants one. macOS's own has the versions of the app and the system.
        request.setValue("en", forHTTPHeaderField: "Accept-Language") // or it would be the user's languages
        request.httpShouldHandleCookies = false
        return request
    }

    @Sendable public static func latestVersion() async throws -> AppVersion {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: OnlyGitHub())
        return try version(in: data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func version(in data: Data, status: Int) throws -> AppVersion {
        struct Release: Decodable { let tag_name: String }
        guard status == 200 else { throw UpdateProblem(message: "GitHub didn't answer the question (\(status)). Try again later.", wasAnswered: true) }
        guard data.count < 1 << 20, let release = try? JSONDecoder().decode(Release.self, from: data), let version = AppVersion(release.tag_name) else {
            throw UpdateProblem(message: "GitHub's answer has no version number in it.", wasAnswered: true)
        }
        return version
    }

    static func mayGoOn(to url: URL?) -> Bool { url?.scheme == "https" && url?.host() == latest.host() }

    private final class OnlyGitHub: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            Releases.mayGoOn(to: request.url) ? request : nil
        }
    }
}
