import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 固定の結果を返す偽の認識。`failure`を与えると投げる
private struct FakeRecognizer: BatchRecognizer {
    var phrases: [TranscribedPhrase] = []
    var failure: (any Error)?

    func recognize(
        source: MappedPCMSampleSource, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscribedPhrase] {
        progress(1)
        if let failure { throw failure }
        return phrases
    }
}

private struct Boom: Error {}

/// 取り消されるまで待ち、取り消しを`CancellationError`ではなく自分のerror型で返す偽の認識（SpeechAnalyzerなどの振る舞い）
private struct CancelledInItsOwnWay: BatchRecognizer {
    func recognize(
        source: MappedPCMSampleSource, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscribedPhrase] {
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            throw Boom()
        }
        return []
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

final class DualBatchRecognizerTests: XCTestCase {
    private func phrase(_ text: String, _ start: Int64, _ end: Int64) -> TranscribedPhrase {
        TranscribedPhrase(runs: [TranscriptRun(text: text, startMS: start, endMS: end)], confidence: 0.8)
    }

    private func source() throws -> MappedPCMSampleSource {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("dual-\(UUID().uuidString).pcm")
        try CapturePCM.encode([0, 0, 0, 0]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return try MappedPCMSampleSource(url: url)
    }

    func testPairsEachSpeechPhraseWithTheOverlappingDictationPhrases() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("今日は晴れ", 0, 2_000), phrase("明日は雨", 5_000, 7_000)],
            dictation: [phrase("きょうは晴れ。", 100, 2_100), phrase("遠い発話", 20_000, 21_000)])

        XCTAssertEqual(items.map(\.phrase.runs.first?.text), ["今日は晴れ", "明日は雨"])
        XCTAssertEqual(items[0].candidates.map(\.engine), [.speech, .dictation])
        XCTAssertEqual(items[0].candidates.map(\.text), ["今日は晴れ", "きょうは晴れ。"])
        XCTAssertEqual(items[1].candidates.map(\.engine), [.speech])
    }

    func testPairKeepsSpeechOrderAndDropsEmptyPhrases() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("一", 0, 1_000), TranscribedPhrase(runs: [], confidence: nil), phrase("  ", 1_000, 2_000), phrase("二", 3_000, 4_000)],
            dictation: [])

        XCTAssertEqual(items.map(\.candidates.first?.text), ["一", "二"])
        XCTAssertTrue(items.allSatisfy { $0.candidates.count == 1 })
    }

    func testPairDoesNotGiveADictationPhraseSplitHalfAndHalfToEitherSpeechPhrase() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("一", 0, 1_000), phrase("二", 1_000, 2_000)], dictation: [phrase("一二", 0, 2_000)])

        XCTAssertEqual(items.map(\.candidates.count), [1, 1])
    }

    func testPairDoesNotGiveALongDictationPhraseToSpeechPhrasesThatEachHoldLessThanHalfOfIt() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("一", 1_000, 5_000), phrase("二", 5_000, 9_000)], dictation: [phrase("一二", 0, 10_000)])

        XCTAssertEqual(items.map(\.candidates.count), [1, 1])
    }

    private func timed(_ runs: [(String, Int64, Int64)]) -> TranscribedPhrase {
        TranscribedPhrase(runs: runs.map { TranscriptRun(text: $0.0, startMS: $0.1, endMS: $0.2) }, confidence: 0.7)
    }

    func testADictationPhraseSpanningTwoSpeechPhrasesIsSlicedByItsRuns() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("前の句", 0, 5_000), phrase("後の句", 5_000, 10_000)],
            dictation: [timed([("まえ", 0, 2_500), ("の", 2_500, 5_000), ("あと", 5_000, 7_500), ("の", 7_500, 10_000)])])

        XCTAssertEqual(items.map { $0.candidates.map(\.text) }, [["前の句", "まえの"], ["後の句", "あとの"]])
        XCTAssertEqual(items[1].candidates[1].startMS, 5_000)
        XCTAssertEqual(items[1].candidates[1].endMS, 10_000)
        XCTAssertEqual(items[1].candidates[1].confidence, 0.7)
    }

    func testARunStraddlingTheBoundaryGoesToThePhraseHoldingMostOfIt() {
        let items = DualBatchRecognizer.pair(
            speech: [phrase("前", 0, 5_000), phrase("後", 5_000, 10_000)],
            dictation: [timed([("まえ", 0, 4_000), ("またぎ", 4_000, 7_000), ("あと", 7_000, 10_000)])])

        // 「またぎ」は4〜7秒で、後の句に2秒、前の句に1秒
        XCTAssertEqual(items.map { $0.candidates.map(\.text) }, [["前", "まえ"], ["後", "またぎあと"]])
    }

    func testADictationPhraseWithoutUsableRunsFallsBackToTheEightyPercentRule() {
        // runが1つ（切れない）。6割・4割に割れるので、どちらの句にも付かない
        let single = DualBatchRecognizer.pair(
            speech: [phrase("前", 0, 6_000), phrase("後", 6_000, 10_000)], dictation: [phrase("前後", 0, 10_000)])
        // runの範囲が句全体と同じ（時刻が無い）。同じく切れない
        let untimed = DualBatchRecognizer.pair(
            speech: [phrase("前", 0, 6_000), phrase("後", 6_000, 10_000)],
            dictation: [timed([("まえ", 0, 10_000), ("あと", 0, 10_000)])])

        XCTAssertEqual(single.map(\.candidates.count), [1, 1])
        XCTAssertEqual(untimed.map(\.candidates.count), [1, 1])
    }

    func testTranscribeRunsBothRecognizersAndPairsTheirResults() async throws {
        let items = try await DualBatchRecognizer.transcribe(
            source: try source(), speech: FakeRecognizer(phrases: [phrase("今日", 0, 1_000)]),
            dictation: FakeRecognizer(phrases: [phrase("きょう", 0, 1_000)]), progress: { _ in })

        XCTAssertEqual(items.first?.candidates.map(\.text), ["今日", "きょう"])
    }

    func testSingleModeUsesOnlySpeech() async throws {
        let items = try await DualBatchRecognizer.transcribe(
            source: try source(), speech: FakeRecognizer(phrases: [phrase("今日", 0, 1_000)]), dictation: nil,
            progress: { _ in })

        XCTAssertEqual(items.first?.candidates.map(\.engine), [.speech])
    }

    func testDictationFailureFallsBackToSpeechOnlyAndLogs() async throws {
        let logs = Box<[String]>([])
        let items = try await DualBatchRecognizer.transcribe(
            source: try source(), speech: FakeRecognizer(phrases: [phrase("今日", 0, 1_000)]),
            dictation: FakeRecognizer(failure: Boom()), log: { message in logs.update { $0.append(message) } },
            progress: { _ in })

        XCTAssertEqual(items.first?.candidates.map(\.engine), [.speech])
        XCTAssertEqual(logs.value.count, 1)
    }

    func testSpeechFailureIsThrown() async throws {
        let source = try source()
        do {
            _ = try await DualBatchRecognizer.transcribe(
                source: source, speech: FakeRecognizer(failure: Boom()), dictation: FakeRecognizer(), progress: { _ in })
            XCTFail("Sの失敗は投げる")
        } catch is Boom {}
    }

    func testProgressIsTheMeanOfBothRecognizers() async throws {
        let reported = Box<[Double]>([])
        _ = try await DualBatchRecognizer.transcribe(
            source: try source(), speech: FakeRecognizer(), dictation: FakeRecognizer(),
            progress: { fraction in reported.update { $0.append(fraction) } })

        XCTAssertEqual(reported.value.sorted(), [0.5, 1.0])
    }

    func testADictationErrorThrownWhileCancelledIsNotLoggedAsADictationFailure() async throws {
        let source = try source()
        let logs = Box<[String]>([])
        let task = Task {
            try await DualBatchRecognizer.transcribe(
                source: source, speech: CancelledInItsOwnWay(), dictation: CancelledInItsOwnWay(),
                log: { message in logs.update { $0.append(message) } }, progress: { _ in })
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        let result = await task.result
        if case .success = result { XCTFail("取り消された認識は成功にならない") }
        XCTAssertEqual(logs.value, [], "取り消しをDの失敗として縮退させない")
    }
}
