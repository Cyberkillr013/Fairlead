import Foundation
import Synchronization
import Testing
@testable import FairleadKit

/// Answers instead of GitHub, and counts the questions.
private final class FakeReleases: Sendable {
    let answer: Mutex<Result<String, UpdateProblem>>, count = Mutex(0)
    init(_ version: String) { answer = Mutex(.success(version)) }
    @Sendable func latest() async throws -> AppVersion {
        count.withLock { $0 += 1 }
        return AppVersion(try answer.withLock { try $0.get() })!
    }
    var asked: Int { count.withLock { $0 } }
}

@MainActor private final class Fixture {
    let suite = FileManager.default.temporaryDirectory.appending(path: "fairlead-test-\(UUID())").path, store: UserDefaults, releases: FakeReleases
    init(_ latest: String) { store = UserDefaults(suiteName: suite)!; releases = FakeReleases(latest) }
    func app(_ version: String?) -> Updates { Updates(current: version.flatMap(AppVersion.init), store: store, latest: releases.latest) }
    isolated deinit { store.removePersistentDomain(forName: suite) }
}

@MainActor @Suite struct UpdatesTests {
    @Test func versions() throws {
        #expect(AppVersion("v0.2.1")?.description == "0.2.1")
        #expect(try #require(AppVersion("0.2.10")) > #require(AppVersion("0.2.9")), "numbers, not text")
        #expect(try #require(AppVersion("1.0.0")) > #require(AppVersion("0.99.99")))
        for bad in ["", "v", "0.2", "0.2.1.1", "0.2.1-beta", "0..1", "-1.0.0", "0.2.+1", "0.2.1 ", "0.2.٣", "vv0.2.1", "0.2.99999999999999999999", "https://x.example/0.2.1"] {
            #expect(AppVersion(bad) == nil, "\(bad)")
        }
    }

    @Test func offersOnlyNewerVersions() async {
        for (latest, offered) in [("0.2.2", true), ("0.2.1", false), ("0.1.9", false)] {
            let f = Fixture(latest), app = f.app("0.2.1")
            await app.lookIfDue()
            #expect((app.available?.description == latest) == offered, "\(latest)")
        }
    }

    @Test func looksOnceADay() async {
        let f = Fixture("0.2.2"), start = Date.now, app = f.app("0.2.1")
        await app.lookIfDue(at: start)
        await app.lookIfDue(at: start + 86_399)
        await f.app("0.2.1").lookIfDue(at: start + 60)
        #expect(f.releases.asked == 1, "also after starting again")
        #expect(f.app("0.2.1").available?.description == "0.2.2", "which still knows what it found")
        #expect(f.app("0.2.2").available == nil, "but not after the update")
        await app.lookIfDue(at: start + 86_400)
        #expect(f.releases.asked == 2)
        await app.lookIfDue(at: start - 86_400)
        #expect(f.releases.asked == 3, "a clock that was wrong doesn't stop it")
    }

    @Test func turnedOffItNeverAsks() async {
        let f = Fixture("0.2.2")
        await f.app("0.2.1").lookIfDue()
        f.store.set(false, forKey: Setting.looksForUpdates.name)
        let app = f.app("0.2.1")
        await app.lookIfDue(at: .now + 1_000_000)
        #expect(app.available == nil && f.releases.asked == 1)
        #expect(await app.lookNow() == .new(AppVersion("0.2.2")!), "unless the user does")
    }

    @Test func dismissedStaysAwayUntilTheNextOne() async {
        let f = Fixture("0.2.2"), app = f.app("0.2.1"), day = 100_000.0
        await app.lookIfDue()
        app.dismiss()
        #expect(app.available == nil && f.app("0.2.1").available == nil)
        await app.lookIfDue(at: .now + day)
        #expect(app.available == nil && f.releases.asked == 2)
        f.releases.answer.withLock { $0 = .success("0.2.3") }
        await app.lookIfDue(at: .now + 2 * day)
        #expect(app.available?.description == "0.2.3")
        app.dismiss()
        #expect(await app.lookNow() == .new(AppVersion("0.2.3")!))
        #expect(app.available?.description == "0.2.3", "asked for, so shown again")
    }

    @Test func problemsAreQuietAndTriedAgain() async {
        let f = Fixture("0.2.2"), app = f.app("0.2.1"), now = Date.now
        f.releases.answer.withLock { $0 = .failure(UpdateProblem(message: "offline", wasAnswered: false)) }
        await app.lookIfDue(at: now)
        await app.lookIfDue(at: now + 3600)
        #expect(f.releases.asked == 2 && app.available == nil)
        f.releases.answer.withLock { $0 = .failure(UpdateProblem(message: "busy", wasAnswered: true)) }
        await app.lookIfDue(at: now + 7200)
        await app.lookIfDue(at: now + 10_800)
        #expect(f.releases.asked == 3, "GitHub isn't asked more than once a day")
        #expect(await app.lookNow() == .failed("busy"))
    }

    @Test func aProgramWithoutAVersionNeverAsks() async {
        let f = Fixture("0.2.2"), app = f.app(nil)
        await app.lookIfDue()
        #expect(f.releases.asked == 0 && app.available == nil)
    }

    @Test func onlyAVersionIsTakenFromTheAnswer() throws {
        func read(_ text: String, _ status: Int = 200) throws -> String { try Releases.version(in: Data(text.utf8), status: status).description }
        #expect(try read(#"{"tag_name": "v0.3.0", "html_url": "https://bad.example/"}"#) == "0.3.0")
        for bad in ["", "{}", "[]", #"{"tag_name": "v0.3.0<b>"}"#, #"{"tag_name": 3}"#, "<html>Sign in to the Wi-Fi</html>"] {
            #expect(throws: UpdateProblem.self, "\(bad)") { try read(bad) }
        }
        for status in [0, 301, 403, 404, 500] { #expect(throws: UpdateProblem.self) { try read(#"{"tag_name": "v0.3.0"}"#, status) } }
    }

    @Test func theQuestionSaysNothingAboutTheUser() {
        let request = Releases.request
        #expect(request.url?.scheme == "https" && request.url?.query() == nil && request.httpBody == nil)
        #expect(request.allHTTPHeaderFields == ["Accept": "application/vnd.github+json", "User-Agent": "Fairlead", "Accept-Language": "en"])
        #expect(!request.httpShouldHandleCookies)
        #expect(Releases.mayGoOn(to: URL(string: "https://api.github.com/repositories/1/releases/latest")))
        for bad in ["http://api.github.com/x", "https://api.github.com.bad.example/", "https://bad.example/"] { #expect(!Releases.mayGoOn(to: URL(string: bad))) }
    }
}
