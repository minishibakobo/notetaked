import NotetakeCore
import XCTest

@testable import NotetakeEngine

private actor Barrier {
    private var arrived = 0
    func arrive() { arrived += 1 }
    func isComplete(_ count: Int) -> Bool { arrived >= count }
}

private func phrase(_ text: String, _ start: Int64, _ end: Int64) -> TranscribedPhrase {
    TranscribedPhrase(runs: [TranscriptRun(text: text, startMS: start, endMS: end)], confidence: nil)
}

private func item(_ text: String, _ start: Int64, _ end: Int64, dictation: String? = nil) -> DualBatchRecognizer.Item {
    (
        phrase(text, start, end),
        [FusionCandidate(engine: .speech, text: text, startMS: start, endMS: end)]
            + (dictation.map { [FusionCandidate(engine: .dictation, text: $0, startMS: start, endMS: end)] } ?? [])
    )
}

final class FinalizeRunnerTests: XCTestCase {
    private let mic = InputDevice(name: "外部マイク", uid: "ext", spatial: false)

    private func sessionDirectory(sources: [Source], samples: Int = 48_000) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        for source in sources {
            try CapturePCM.encode([Float](repeating: 0, count: samples)).write(
                to: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: source))
            let encoder = JSONEncoder()
            var meta = [try encoder.encode(CaptureMetaLine.anchor(CaptureAnchor(sample: 0, ms: 1_000_000)))]
            if source == .mic { meta.append(try encoder.encode(CaptureMetaLine.device(sample: 0, device: mic))) }
            try Data(meta.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n").utf8 + [0x0A]).write(
                to: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source))
        }
        return directory
    }

    private func engines(
        items: @escaping @Sendable (MappedPCMSampleSource) -> [DualBatchRecognizer.Item],
        turns: [SpeakerTurn] = []
    ) -> FinalizeEngines {
        FinalizeEngines(
            transcribe: { source, _ in items(source) },
            diarize: { _, _, _ in
                OfflineSpeakerDiarization.Output(turns: turns, centroids: ["S1": [1, 0], "S2": [0, 1]])
            })
    }

    func testTurnsEachSourceIntoUtterancesWithOneCandidatesLineEach() async throws {
        let directory = try sessionDirectory(sources: [.mic, .system])
        let engines = engines(
            items: { _ in [item("一つ目", 0, 1_000, dictation: "ひとつめ"), item("二つ目", 1_000, 2_000)] },
            turns: [SpeakerTurn(speaker: "S1", startMS: 0, endMS: 1_000), SpeakerTurn(speaker: "S2", startMS: 1_000, endMS: 2_000)])

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 3, speakers: nil, engines: engines, progress: { _, _, _ in })

        XCTAssertEqual(output.result.run, 3)
        XCTAssertEqual(output.result.sources.map(\.source), [.mic, .system])
        let utterances = output.result.sources.flatMap(\.utterances)
        XCTAssertEqual(utterances.count, 4)
        XCTAssertEqual(output.candidates.map(\.utterance), utterances.map(\.id))
        XCTAssertEqual(output.candidates.map(\.primary.text), ["一つ目", "二つ目", "一つ目", "二つ目"])
        XCTAssertEqual(output.candidates.first?.secondaries.map(\.text), ["ひとつめ"])
        XCTAssertTrue(output.candidates.allSatisfy { $0.fused == nil })
        XCTAssertEqual(output.result.sources[0].utterances.first?.input, mic)
    }

    func testSilentAudioFinishesWithNoUtterancesAndNoCandidates() async throws {
        let directory = try sessionDirectory(sources: [.mic])

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: nil, engines: engines(items: { _ in [] }),
            progress: { _, _, _ in })

        XCTAssertEqual(output.result.sources.map(\.utterances.count), [0])
        XCTAssertTrue(output.candidates.isEmpty)
    }

    func testAnEmptyPCMFileProducesAnEmptySourceWithoutCallingTheEngines() async throws {
        let directory = try sessionDirectory(sources: [.mic], samples: 0)
        let called = Barrier()
        let engines = FinalizeEngines(
            transcribe: { _, _ in await called.arrive(); return [] },
            diarize: { _, _, _ in await called.arrive(); return OfflineSpeakerDiarization.Output(turns: [], centroids: [:]) })

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: nil, engines: engines, progress: { _, _, _ in })

        XCTAssertEqual(output.result.sources.map(\.utterances.count), [0])
        let engineCalls = await called.isComplete(1)
        XCTAssertFalse(engineCalls)
    }

    func testThrowsWithoutAnyRawAudio() async throws {
        let directory = try sessionDirectory(sources: [])
        do {
            _ = try await FinalizeRunner.run(
                sessionDirectory: directory, run: 1, speakers: nil, engines: engines(items: { _ in [] }),
                progress: { _, _, _ in })
            XCTFail("生音声が無ければ投げる")
        } catch FinalizeRunnerError.noRawAudio {}
    }

    func testSourcesAreProcessedConcurrently() async throws {
        let directory = try sessionDirectory(sources: [.mic, .system])
        let barrier = Barrier()
        // 順に処理すると、1つ目のsourceが2つ目の到着を待ち続けて終わらない
        let engines = FinalizeEngines(
            transcribe: { _, _ in
                await barrier.arrive()
                for _ in 0..<500 {
                    if await barrier.isComplete(2) { return [] }
                    try await Task.sleep(for: .milliseconds(10))
                }
                throw CancellationError()
            },
            diarize: { _, _, _ in OfflineSpeakerDiarization.Output(turns: [], centroids: [:]) })

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: nil, engines: engines, progress: { _, _, _ in })

        XCTAssertEqual(output.result.sources.map(\.source), [.mic, .system])
    }

    func testPassesTheRequestedSpeakerCountAndReportsProgressPerSourceAndStage() async throws {
        let directory = try sessionDirectory(sources: [.system])
        let seen = SpeakerBox()
        let engines = FinalizeEngines(
            transcribe: { _, progress in progress(0.5); return [] },
            diarize: { _, speakers, progress in
                await seen.set(speakers)
                progress(0.25)
                return OfflineSpeakerDiarization.Output(turns: [], centroids: [:])
            })
        let reports = ReportBox()

        _ = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: 3, engines: engines,
            progress: { source, stage, fraction in reports.add("\(source.rawValue)-\(stage.rawValue)-\(fraction)") })

        let speakers = await seen.value
        XCTAssertEqual(speakers, 3)
        XCTAssertEqual(reports.sorted, ["system-diarize-0.25", "system-transcribe-0.5"])
    }
}

private actor SpeakerBox {
    private(set) var value: Int?
    func set(_ value: Int?) { self.value = value }
}

private final class ReportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var sorted: [String] { lock.withLock { items.sorted() } }
}
