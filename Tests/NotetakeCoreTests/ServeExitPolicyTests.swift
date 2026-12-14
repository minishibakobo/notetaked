import Foundation
import Testing
@testable import NotetakeCore

@Test func exitWithNonZeroCodeIsReportedAsCode() {
    let verdict = ServeExitPolicy.verdict(code: 1, terminatedBySignal: false)
    #expect(verdict.exitText == "code 1")
    #expect(verdict.reportsError)
}

@Test func exitWithZeroCodeIsNotReported() {
    let verdict = ServeExitPolicy.verdict(code: 0, terminatedBySignal: false)
    #expect(verdict.exitText == "code 0")
    #expect(!verdict.reportsError)
}

@Test func exitBySignalIsReportedEvenWhenTheNumberIsZero() {
    let verdict = ServeExitPolicy.verdict(code: 9, terminatedBySignal: true)
    #expect(verdict.exitText == "signal 9")
    #expect(verdict.reportsError)
    #expect(ServeExitPolicy.verdict(code: 0, terminatedBySignal: true).reportsError)
}

@Test func shortLivedServeCountsAsConsecutiveFailure() {
    let now = Date(timeIntervalSince1970: 1_000)
    let startedAt = now.addingTimeInterval(-29)
    #expect(ServeExitPolicy.consecutiveFailures(previous: 2, startedAt: startedAt, now: now) == 3)
}

@Test func stableServeResetsConsecutiveFailuresToOne() {
    let now = Date(timeIntervalSince1970: 1_000)
    let startedAt = now.addingTimeInterval(-30)
    #expect(ServeExitPolicy.consecutiveFailures(previous: 5, startedAt: startedAt, now: now) == 1)
}

@Test func unknownStartTimeCountsAsZeroSecondsAlive() {
    let now = Date(timeIntervalSince1970: 1_000)
    #expect(ServeExitPolicy.consecutiveFailures(previous: 0, startedAt: nil, now: now) == 1)
    #expect(ServeExitPolicy.consecutiveFailures(previous: 4, startedAt: nil, now: now) == 5)
}

@Test func launchErrorOnlyCountsUp() {
    #expect(ServeExitPolicy.consecutiveFailuresAfterLaunchError(previous: 0) == 1)
    #expect(ServeExitPolicy.consecutiveFailuresAfterLaunchError(previous: 6) == 7)
}

@Test func orphanPidsExcludeOwnClientAndSelf() {
    let pids = ServeExitPolicy.orphanPids(
        pgrepOutput: "100\n200\n300\n", ownClientPid: 200, selfPid: 300)
    #expect(pids == [100])
}

@Test func orphanPidsKeepAllWhenThereIsNoOwnClient() {
    let pids = ServeExitPolicy.orphanPids(pgrepOutput: "100\n200\n", ownClientPid: nil, selfPid: 999)
    #expect(pids == [100, 200])
}

@Test func orphanPidsIgnoreBlankAndNonNumericLines() {
    let pids = ServeExitPolicy.orphanPids(
        pgrepOutput: "  100 \n\nabc\n200", ownClientPid: nil, selfPid: 999)
    #expect(pids == [100, 200])
}

@Test func orphanPidsOfEmptyOutputAreEmpty() {
    #expect(ServeExitPolicy.orphanPids(pgrepOutput: "", ownClientPid: nil, selfPid: 1).isEmpty)
}
