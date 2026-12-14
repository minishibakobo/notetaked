import Foundation
import Testing

@testable import NotetakeCore

private func sessionDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("policy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@Test func theAttemptIsCountedBeforeTheFirstStageStarts() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FinalizeAttempts.write(1, sessionDirectory: directory)

    let attempt = FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full)

    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 2, "落ちて例外を投げられなくても数えている")
    #expect(attempt.before == 1 && attempt.counted && attempt.problems.isEmpty)
}

@Test func anImportOnlyJobIsNotCountedAtTheStartButAFailureCountsOnce() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FinalizeAttempts.write(1, sessionDirectory: directory)

    let attempt = FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .importOnly)
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 1)

    let failure = FinalizeFailurePolicy.failed(attempt, manual: false)
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 2)
    #expect(failure.count == 2 && failure.verdict == .retry(after: 600))
}

@Test func anAutomaticFailureKeepsTheCountItAlreadyHasAndReturnsTheNextDelayThenGivesUp() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    var verdicts: [FinalizeFailurePolicy.Verdict] = []
    for _ in 1...4 {
        let attempt = FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full)
        verdicts.append(FinalizeFailurePolicy.failed(attempt, manual: false).verdict)
    }
    #expect(verdicts == [.retry(after: 60), .retry(after: 600), .retry(after: 3_600), .gaveUp])
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 4)
}

@Test func aManualRequestResetsTheCountSoTheNextFailureIsTheFirstOne() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FinalizeAttempts.write(4, sessionDirectory: directory)  // 自動の再試行を使い切った

    FinalizeFailurePolicy.manualRequested(sessionDirectory: directory)
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 0)

    let failure = FinalizeFailurePolicy.failed(
        FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full), manual: false)
    #expect(failure.verdict == .retry(after: 60), "数え直し。即gaveUpにならない")
}

@Test func successClearsTheCount() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full)

    FinalizeFailurePolicy.succeeded(sessionDirectory: directory)

    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 0)
}

@Test func cancellationAndAManualFailureRestoreTheCountFromBeforeTheStart() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FinalizeAttempts.write(2, sessionDirectory: directory)

    FinalizeFailurePolicy.cancelled(FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full))
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 2)

    let failure = FinalizeFailurePolicy.failed(
        FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full), manual: true)
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 2)
    #expect(failure.verdict == .manual && failure.count == 2)
}

@Test func cancellingAnImportOnlyJobLeavesTheCountAlone() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try FinalizeAttempts.write(3, sessionDirectory: directory)

    FinalizeFailurePolicy.cancelled(FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .importOnly))

    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 3)
}

@Test func anUnreadableCountIsCountedAsZeroAndReported() throws {
    let directory = try sessionDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try AtomicFile.write(Data("x".utf8), to: CaptureSessionPaths.finalizeAttemptsURL(sessionDirectory: directory))

    let attempt = FinalizeFailurePolicy.begin(sessionDirectory: directory, kind: .full)

    #expect(attempt.before == 0)
    #expect(try FinalizeAttempts.read(sessionDirectory: directory) == 1)
    #expect(attempt.problems.count == 1)
    if case .countUnreadable = attempt.problems[0] {} else { Issue.record("読めない回数の問題が出ていない") }
}
