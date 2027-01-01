import Foundation
import Testing
import FairleadKit

@Suite struct RetryPlanTests {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    @Test func countsDownAndStops() throws {
        var plan = try #require(RetryPlan(reason: "x", seconds: 60, now: start))
        #expect(plan.remaining(at: start) == 60)
        #expect(plan.remaining(at: start + 0.2) == 60)
        #expect(plan.remaining(at: start + 59.5) == 1)
        #expect(plan.remaining(at: start + 60) == 0 && plan.isOver(at: start + 60))
        #expect(plan.remaining(at: start + 500) == 0, "also after the Mac slept")
        #expect(plan.next(at: start + 60) == nil)
    }

    @Test func triesQuicklyFirstAndNeverPastTheEnd() throws {
        var plan = try #require(RetryPlan(reason: "x", seconds: 60, now: start)), at = start, waits: [Duration] = []
        while let wait = plan.next(at: at) {
            waits.append(wait)
            at += Double(wait.components.seconds) + Double(wait.components.attoseconds) / 1e18 + 0.01
            #expect(waits.count < 100)
        }
        #expect(waits.first == .seconds(0.5))
        #expect((18...25).contains(waits.count), "\(waits.count)")
        #expect(at.timeIntervalSince(start) < 61.5)
    }

    @Test func offMeansOff() { #expect(RetryPlan(reason: "x", seconds: 0) == nil) }

    @Test func aServerThatHangsUpAfterThePasswordIsNotAskedForEver() throws {
        var plan = try #require(RetryPlan(reason: "x", seconds: 60, now: start))
        let first = plan.stopsAfterPassword(), second = plan.stopsAfterPassword()
        #expect(!first, "once can be the network")
        #expect(second)
    }

    @Test func droppingAgainAtOnceDoesNotStartANewMinute() throws {
        var plan = try #require(RetryPlan(reason: "x", seconds: 60, now: start))
        _ = plan.next(at: start)
        #expect(plan.continued(reason: "y", at: start) == nil, "it never came back")
        plan.isBack(at: start + 10)
        let again = try #require(plan.continued(reason: "y", at: start + 15))
        #expect(again.reason == "y" && again.deadline == plan.deadline && again.attempts == 1)
        #expect(plan.continued(reason: "y", at: start + 41) == nil, "it had lasted, so it gets a new minute")
    }
}
