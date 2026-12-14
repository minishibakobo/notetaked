import Foundation
import Testing

@testable import NotetakeCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 86_400

private func inspection(
    marker: Bool = false, files: [String] = ["a.pcm"], age: TimeInterval? = 8 * day
) -> RawAudioPruner.Inspection {
    RawAudioPruner.Inspection(
        hasRefinalizeMarker: marker, rawFiles: files.map { URL(fileURLWithPath: "/c/\($0)") },
        finishedAt: age.map { now.addingTimeInterval(-$0) }, finalizeResult: URL(fileURLWithPath: "/c/finalize.json"))
}

private func plan(
    _ facts: [RawSessionFacts], recording: String? = nil, inspect: @escaping (String) -> RawAudioPruner.Inspection
) -> [RawAudioPruner.Item] {
    RawAudioPruner.plan(facts: facts, recordingPrefix: recording, now: now, inspect: inspect)
}

@Test func aFinalizedRecordingPastTheRetentionIsPlannedWithItsFinalizeResult() {
    let items = plan([RawSessionFacts(prefix: "a", latestFinalizedRun: 1, resultRun: 1)]) { _ in inspection() }
    #expect(items.map(\.prefix) == ["a"])
    #expect(items[0].files.map(\.lastPathComponent) == ["a.pcm", "finalize.json"])
}

@Test func theRetentionBoundaryIsExclusive() {
    let facts = [RawSessionFacts(prefix: "a", latestFinalizedRun: 1)]
    #expect(plan(facts) { _ in inspection(age: 7 * day) }.isEmpty)
    #expect(plan(facts) { _ in inspection(age: 7 * day + 1) }.count == 1)
}

@Test func recordingsThatAreNotYetFinalizedOrHaveAnUnimportedResultAreKept() {
    #expect(plan([RawSessionFacts(prefix: "a")]) { _ in inspection() }.isEmpty)
    #expect(plan([RawSessionFacts(prefix: "a", latestFinalizedRun: 1, resultRun: 2)]) { _ in inspection() }.isEmpty)
}

@Test func aRecordingWithARefinalizeMarkerOrBeingRecordedOrWithoutRawFilesIsKept() {
    let facts = [RawSessionFacts(prefix: "a", latestFinalizedRun: 1)]
    #expect(plan(facts) { _ in inspection(marker: true) }.isEmpty)
    #expect(plan(facts, recording: "a") { _ in inspection() }.isEmpty)
    #expect(plan(facts) { _ in inspection(files: []) }.isEmpty)
    #expect(plan(facts) { _ in inspection(age: nil) }.isEmpty, "一段目の済んだ時刻が分からなければ消さない")
}

@Test func inspectingADirectoryFindsTheRawFilesAndTheMarker() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("prune-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data().write(to: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .mic))
    try Data().write(to: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: .mic))
    try RefinalizeMarker.write(speakers: nil, captureDirectory: directory)

    let found = RawAudioPruner.inspect(captureDirectory: directory)

    #expect(found.rawFiles.map(\.lastPathComponent).sorted() == ["mic.meta.jsonl", "mic.pcm"])
    #expect(found.hasRefinalizeMarker)
    #expect(found.finishedAt != nil, "finalize.jsonが無ければ生音声の更新時刻")
}
