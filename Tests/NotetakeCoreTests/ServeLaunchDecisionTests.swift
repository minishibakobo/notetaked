import Testing
@testable import NotetakeCore

private func decide(
    shuttingDown: Bool = false, hasOutput: Bool = true, inFlight: Bool = false,
    current: Bool = false, recording: Bool = false
) -> ServeLaunchDecision {
    ServeLaunchDecision.decide(
        isShuttingDown: shuttingDown, hasOutputDirectory: hasOutput, restartInFlight: inFlight,
        isRunningWithCurrentArguments: current, isRecording: recording)
}

@Test func shuttingDownBeatsEverythingElse() {
    #expect(decide(shuttingDown: true, hasOutput: false, inFlight: true, current: true, recording: true) == .shuttingDown)
}

@Test func withoutAnOutputDirectoryNothingStarts() {
    #expect(decide(hasOutput: false, inFlight: true, recording: true) == .noOutputDirectory)
}

@Test func aRestartInFlightDefersEvenWhenTheArgumentsMatch() {
    #expect(decide(inFlight: true, current: true) == .deferRestart)
}

@Test func aRunningServeWithTheCurrentArgumentsIsKeptEvenWhileRecording() {
    #expect(decide(current: true, recording: true) == .keepRunning)
}

@Test func changedArgumentsWaitForTheRecordingToStop() {
    #expect(decide(current: false, recording: true) == .deferRestart)
}

@Test func changedArgumentsOrNoServeRestartRightAwayWhenIdle() {
    #expect(decide(current: false, recording: false) == .restartNow)
}
