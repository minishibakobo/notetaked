import Foundation
import NotetakeCore
import NotetakeEngine
import Testing

@testable import notetaked

private let device = InputDevice(name: "外部マイク", uid: "ext", spatial: false)

private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-\(UUID().uuidString)")
    let prefix = "2026-12-11_100000"
    var output: URL { root.appendingPathComponent("out") }
    var sessionDirectory: URL { CaptureSessionPaths.sessionDirectory(prefix: prefix, baseTemporaryDirectory: root.appendingPathComponent("raw")) }

    init(withSessionInfo: Bool = true) throws {
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        try CapturePCM.encode([Float](repeating: 0, count: 32_000)).write(
            to: CaptureSessionPaths.pcmURL(sessionDirectory: sessionDirectory, source: .mic))
        let encoder = JSONEncoder()
        let meta = [CaptureMetaLine.anchor(CaptureAnchor(sample: 0, ms: 1_000_000)), .device(sample: 0, device: device)]
            .map { String(decoding: try! encoder.encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        try Data(meta.utf8).write(to: CaptureSessionPaths.metaURL(sessionDirectory: sessionDirectory, source: .mic))
        if withSessionInfo {
            try JSONFile.write(
                CaptureSessionInfo(outputDirectory: output.path, device: "mac1", deviceName: "Mac", owner: "山田"),
                to: CaptureSessionPaths.sessionInfoURL(sessionDirectory: sessionDirectory))
        }
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private func engines(phrases: [String]) -> FinalizeEngines {
    FinalizeEngines(
        transcribe: { _, _ in
            phrases.enumerated().map { index, text in
                let start = Int64(index) * 1_000
                let phrase = TranscribedPhrase(
                    runs: [TranscriptRun(text: text, startMS: start, endMS: start + 1_000)], confidence: nil)
                return (
                    phrase,
                    [
                        FusionCandidate(engine: .speech, text: text, startMS: start, endMS: start + 1_000),
                        FusionCandidate(engine: .dictation, text: text + "D", startMS: start, endMS: start + 1_000),
                    ]
                )
            }
        },
        diarize: { _, _, _ in OfflineSpeakerDiarization.Output(turns: [], centroids: [:]) })
}

@Test func stageOneWritesFinalizeJsonAndOneCandidatesLinePerUtteranceNextToTheOutput() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }

    let result = try await FinalizeChildJob.run(
        sessionDirectory: fixture.sessionDirectory, run: 1, speakers: nil, engines: engines(phrases: ["一つ目", "二つ目"]),
        reporter: FinalizeProgressReporter())

    let written = try #require(
        try JSONFile.read(FinalizeResult.self, from: CaptureSessionPaths.finalizeResultURL(sessionDirectory: fixture.sessionDirectory)))
    #expect(written == result)
    let lines = try CandidatesFile.read(from: SessionFiles.nextCandidatesURL(prefix: fixture.prefix, directory: fixture.output))
    #expect(lines.map(\.utterance) == result.sources.flatMap(\.utterances).map(\.id))
    #expect(lines.count == 2)
    #expect(lines.allSatisfy { $0.fused == nil && $0.secondaries.count == 1 })
}

@Test func theImportedFinalIsWrittenWithoutFusionAndCountsAsTheFirstStage() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let result = try await FinalizeChildJob.run(
        sessionDirectory: fixture.sessionDirectory, run: 1, speakers: nil, engines: engines(phrases: ["一つ目", "二つ目"]),
        reporter: FinalizeProgressReporter())
    let archive = SessionArchive(timeZone: TimeZone(identifier: "UTC")!)
    try Data().write(to: SessionFiles.timedURL(prefix: fixture.prefix, directory: fixture.output))
    let info = CaptureSessionInfo(outputDirectory: fixture.output.path, device: "mac1", deviceName: "Mac", owner: "山田")

    _ = try await archive.importFinalize(result: result, info: info, prefix: fixture.prefix, receivedAt: 0)

    let final = try String(contentsOf: SessionFiles.finalURL(prefix: fixture.prefix, directory: fixture.output), encoding: .utf8)
    #expect(final.contains("一つ目") && final.contains("二つ目"))
    #expect(!final.contains("一つ目D"))
}

@Test func silentAudioEndsStageOneWithAnEmptyFinal() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let result = try await FinalizeChildJob.run(
        sessionDirectory: fixture.sessionDirectory, run: 1, speakers: nil, engines: engines(phrases: []),
        reporter: FinalizeProgressReporter())
    let archive = SessionArchive(timeZone: TimeZone(identifier: "UTC")!)
    try Data().write(to: SessionFiles.timedURL(prefix: fixture.prefix, directory: fixture.output))
    let info = CaptureSessionInfo(outputDirectory: fixture.output.path, device: "mac1", deviceName: "Mac", owner: "山田")

    _ = try await archive.importFinalize(result: result, info: info, prefix: fixture.prefix, receivedAt: 0)

    let final = try String(contentsOf: SessionFiles.finalURL(prefix: fixture.prefix, directory: fixture.output), encoding: .utf8)
    #expect(final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(try CandidatesFile.read(from: SessionFiles.nextCandidatesURL(prefix: fixture.prefix, directory: fixture.output)).isEmpty)
}

@Test func withoutSessionJsonTheCandidatesAreWrittenNextToTheRawAudio() async throws {
    let fixture = try Fixture(withSessionInfo: false)
    defer { fixture.cleanUp() }

    _ = try await FinalizeChildJob.run(
        sessionDirectory: fixture.sessionDirectory, run: 1, speakers: nil, engines: engines(phrases: ["一つ目"]),
        reporter: FinalizeProgressReporter())

    #expect(
        FileManager.default.fileExists(
            atPath: SessionFiles.nextCandidatesURL(prefix: fixture.prefix, directory: fixture.sessionDirectory).path))
}

@Test func stageOneLeavesThePreviousRunsCandidatesInPlace() async throws {
    let fixture = try Fixture()
    defer { fixture.cleanUp() }
    let previous = [
        CandidatesLine(
            utterance: UUID(), primary: FusionCandidate(engine: .speech, text: "前回", startMS: 0, endMS: 1_000))
    ]
    let current = SessionFiles.candidatesURL(prefix: fixture.prefix, directory: fixture.output)
    try CandidatesFile.write(previous, to: current)

    _ = try await FinalizeChildJob.run(
        sessionDirectory: fixture.sessionDirectory, run: 2, speakers: nil, engines: engines(phrases: ["今回"]),
        reporter: FinalizeProgressReporter())

    #expect(try CandidatesFile.read(from: current) == previous)
}
