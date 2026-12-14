import Foundation
import Testing
@testable import NotetakeCore

private let now = Date(timeIntervalSince1970: 10_000)

@Test func wakeGraceHoldsFor30SecondsAfterWake() {
    #expect(ServeHealthPolicy.isInWakeGrace(lastWakeAt: now.addingTimeInterval(-29), now: now))
    #expect(!ServeHealthPolicy.isInWakeGrace(lastWakeAt: now.addingTimeInterval(-30), now: now))
    #expect(!ServeHealthPolicy.isInWakeGrace(lastWakeAt: nil, now: now))
}

@Test func safetyNetRestartNeedsAnIdleServeWithNothingScheduled() {
    #expect(ServeHealthPolicy.needsSafetyNetRestart(
        daemonRunning: false, restartInFlight: false, restartScheduled: false, hasServeArguments: true))
}

@Test func safetyNetRestartIsSkippedWhenAnyConditionBlocksIt() {
    #expect(!ServeHealthPolicy.needsSafetyNetRestart(
        daemonRunning: true, restartInFlight: false, restartScheduled: false, hasServeArguments: true))
    #expect(!ServeHealthPolicy.needsSafetyNetRestart(
        daemonRunning: false, restartInFlight: true, restartScheduled: false, hasServeArguments: true))
    #expect(!ServeHealthPolicy.needsSafetyNetRestart(
        daemonRunning: false, restartInFlight: false, restartScheduled: true, hasServeArguments: true))
    #expect(!ServeHealthPolicy.needsSafetyNetRestart(
        daemonRunning: false, restartInFlight: false, restartScheduled: false, hasServeArguments: false))
}

@Test func staleHeartbeatOfRunningServeAfterStartupGraceIsHung() {
    #expect(ServeHealthPolicy.isServeHung(
        heartbeat: .stale, daemonRunning: true, startedAt: now.addingTimeInterval(-30), now: now))
}

@Test func staleHeartbeatWithinStartupGraceIsNotHung() {
    #expect(!ServeHealthPolicy.isServeHung(
        heartbeat: .stale, daemonRunning: true, startedAt: now.addingTimeInterval(-29), now: now))
}

@Test func aliveHeartbeatOrStoppedServeIsNotHung() {
    #expect(!ServeHealthPolicy.isServeHung(
        heartbeat: .alive, daemonRunning: true, startedAt: now.addingTimeInterval(-300), now: now))
    #expect(!ServeHealthPolicy.isServeHung(
        heartbeat: .stale, daemonRunning: false, startedAt: now.addingTimeInterval(-300), now: now))
}

@Test func unknownStartTimeCountsAsLongAgo() {
    #expect(ServeHealthPolicy.isServeHung(heartbeat: .stale, daemonRunning: true, startedAt: nil, now: now))
}
