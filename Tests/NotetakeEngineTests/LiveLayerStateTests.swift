import NotetakeCore
import XCTest

@testable import NotetakeEngine

final class LiveLayerStateTests: XCTestCase {
    private func piece(_ text: String, _ start: Int64, _ end: Int64, final: Bool) -> TranscriptPiece {
        TranscriptPiece(text: text, startMS: start, endMS: end, confidence: nil, isFinal: final)
    }

    private func volatileTexts(_ outputs: [LiveLayerOutput]) -> [String] {
        outputs.compactMap { if case .volatile(let text) = $0 { text } else { nil } }
    }

    private func readies(_ outputs: [LiveLayerOutput]) -> [(primary: FusionCandidate, secondaries: [FusionCandidate])] {
        outputs.compactMap {
            if case .candidatesReady(_, let primary, let secondaries) = $0 { (primary, secondaries) } else { nil }
        }
    }

    func testSpeechVolatileBecomesL0() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let outputs = state.speech(piece("こんに", 0, 500, final: false), nowMS: 0)

        XCTAssertEqual(volatileTexts(outputs), ["こんに"])
    }

    func testSpeechFinalBecomesPrimaryWithSpeechEngine() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let outputs = state.speech(piece("こんにちは", 0, 1_000, final: true), nowMS: 0)

        guard case .primary(_, let candidate, _) = outputs.first else { return XCTFail("primaryが先頭に出る: \(outputs)") }
        XCTAssertEqual(candidate.engine, .speech)
        XCTAssertEqual(candidate.text, "こんにちは")
        XCTAssertEqual(candidate.endMS, 1_000)
    }

    func testNewerVolatileOfEitherEngineIsShown() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let fromSpeech = state.speech(piece("あ", 0, 300, final: false), nowMS: 0)
        let fromDictation = state.dictation(piece("あい", 0, 400, final: false), nowMS: 10)

        XCTAssertEqual(volatileTexts(fromSpeech), ["あ"])
        XCTAssertEqual(volatileTexts(fromDictation), ["あい"])
    }

    func testDictationVolatileEndingBeforeFinalizedRangeDoesNotRewindDisplay() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.speech(piece("今日は晴れ", 0, 3_000, final: true), nowMS: 0)

        let stale = state.dictation(piece("今日は", 0, 2_000, final: false), nowMS: 10)
        let ahead = state.dictation(piece("今日は晴れです", 0, 3_500, final: false), nowMS: 20)

        XCTAssertEqual(volatileTexts(stale), [])
        XCTAssertEqual(volatileTexts(ahead), ["今日は晴れです"])
    }

    func testPrimaryWaitsForOverlappingDictationFinalThenReadyOnce() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.speech(piece("今日は晴れ", 0, 3_000, final: true), nowMS: 0)

        let outputs = state.dictation(piece("きょうは晴れ", 100, 3_100, final: true), nowMS: 2_000)
        let later = state.tick(nowMS: 9_000)

        XCTAssertEqual(readies(outputs).count, 1)
        XCTAssertEqual(readies(outputs).first?.secondaries.map(\.engine), [.dictation])
        XCTAssertEqual(readies(later).count, 0)
    }

    func testPrimaryWithoutDictationIsReadyWithEmptySecondariesAfterWait() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.speech(piece("無言の相手", 0, 3_000, final: true), nowMS: 0)

        XCTAssertEqual(readies(state.tick(nowMS: 3_999)).count, 0)
        let ready = readies(state.tick(nowMS: 4_000))
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready.first?.secondaries.count, 0)
        XCTAssertEqual(readies(state.tick(nowMS: 8_000)).count, 0)
    }

    func testPrimaryUsesDictationVolatileWhenFinalNeverComes() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.dictation(piece("きょうは", 0, 2_500, final: false), nowMS: 0)
        _ = state.speech(piece("今日は", 0, 3_000, final: true), nowMS: 100)

        let ready = readies(state.tick(nowMS: 4_100))

        XCTAssertEqual(ready.first?.secondaries.map(\.text), ["きょうは"])
    }

    func testDrainReleasesEveryPendingPrimaryExactlyOnce() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.speech(piece("一つ目", 0, 1_000, final: true), nowMS: 0)
        _ = state.speech(piece("二つ目", 2_000, 3_000, final: true), nowMS: 100)

        let drained = readies(state.drain())

        XCTAssertEqual(drained.map(\.primary.text), ["一つ目", "二つ目"])
        XCTAssertEqual(readies(state.drain()).count, 0)
    }

    func testEmptyTextProducesNothing() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        XCTAssertTrue(state.speech(piece("", 0, 1_000, final: true), nowMS: 0).isEmpty)
        XCTAssertTrue(state.dictation(piece("", 0, 1_000, final: true), nowMS: 0).isEmpty)
        XCTAssertTrue(state.drain().isEmpty)
    }

    func testDictationLostReleasesWaitingPrimaryAndStopsWaitingForLaterOnes() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.speech(piece("待っている", 0, 1_000, final: true), nowMS: 0)

        let released = readies(state.dictationLost(nowMS: 100))
        let later = readies(state.speech(piece("降格後", 2_000, 3_000, final: true), nowMS: 200))

        XCTAssertEqual(released.map(\.primary.text), ["待っている"])
        XCTAssertEqual(later.map(\.primary.text), ["降格後"])
    }

    func testSingleModeReleasesPrimaryImmediately() {
        var state = LiveLayerState(primaryWaitMS: 0)

        let outputs = state.speech(piece("Sだけ", 0, 1_000, final: true), nowMS: 0)

        XCTAssertEqual(readies(outputs).count, 1)
        XCTAssertEqual(readies(outputs).first?.secondaries.count, 0)
    }
}

final class LagJudgeTests: XCTestCase {
    func testDoesNotDegradeWhileWithinThreshold() {
        var judge = LagJudge()

        XCTAssertFalse(judge.observe(fedEndMS: 50_000, resultEndMS: 40_000, nowMS: 0))
        XCTAssertFalse(judge.observe(fedEndMS: 100_000, resultEndMS: 90_000, nowMS: 60_000))
    }

    func testDegradesWhenLagExceedsThresholdForHoldDuration() {
        var judge = LagJudge()

        XCTAssertFalse(judge.observe(fedEndMS: 20_000, resultEndMS: 9_999, nowMS: 0))
        XCTAssertFalse(judge.observe(fedEndMS: 30_000, resultEndMS: 15_000, nowMS: 10_000))
        XCTAssertFalse(judge.observe(fedEndMS: 35_000, resultEndMS: 20_000, nowMS: 20_000))
        XCTAssertFalse(judge.observe(fedEndMS: 40_000, resultEndMS: 25_000, nowMS: 29_999))
        XCTAssertTrue(judge.observe(fedEndMS: 50_000, resultEndMS: 30_000, nowMS: 30_000))
    }

    func testRecoveryResetsTheHoldTimer() {
        var judge = LagJudge()
        _ = judge.observe(fedEndMS: 20_000, resultEndMS: 0, nowMS: 0)
        _ = judge.observe(fedEndMS: 30_000, resultEndMS: 29_000, nowMS: 20_000)

        XCTAssertFalse(judge.observe(fedEndMS: 60_000, resultEndMS: 40_000, nowMS: 25_000))
        XCTAssertFalse(judge.observe(fedEndMS: 70_000, resultEndMS: 40_000, nowMS: 35_000))
        XCTAssertFalse(judge.observe(fedEndMS: 80_000, resultEndMS: 40_000, nowMS: 45_000))
        XCTAssertTrue(judge.observe(fedEndMS: 90_000, resultEndMS: 40_000, nowMS: 55_000))
    }

    func testLagExactlyAtThresholdIsNotLagging() {
        var judge = LagJudge()

        XCTAssertFalse(judge.observe(fedEndMS: 10_000, resultEndMS: 0, nowMS: 0))
        XCTAssertFalse(judge.observe(fedEndMS: 10_000, resultEndMS: 0, nowMS: 99_000))
    }

    func testSilenceBetweenLaggingResultsIsNotCountedAsContinuedLag() {
        var judge = LagJudge()

        XCTAssertFalse(judge.observe(fedEndMS: 20_000, resultEndMS: 0, nowMS: 0))
        // 40秒、結果が来なかった（無音）。明けの結果が遅れて見えても、30秒続いたとは数えない
        XCTAssertFalse(judge.observe(fedEndMS: 60_000, resultEndMS: 40_000, nowMS: 40_000))
        XCTAssertFalse(judge.observe(fedEndMS: 70_000, resultEndMS: 40_000, nowMS: 50_000))
        XCTAssertFalse(judge.observe(fedEndMS: 80_000, resultEndMS: 40_000, nowMS: 60_000))
        XCTAssertFalse(judge.observe(fedEndMS: 90_000, resultEndMS: 40_000, nowMS: 69_999))
        XCTAssertTrue(judge.observe(fedEndMS: 100_000, resultEndMS: 40_000, nowMS: 70_000))
    }

    func testGapExactlyAtMaxKeepsTheTimer() {
        var judge = LagJudge()

        XCTAssertFalse(judge.observe(fedEndMS: 20_000, resultEndMS: 0, nowMS: 0))
        XCTAssertFalse(judge.observe(fedEndMS: 30_000, resultEndMS: 0, nowMS: 10_000))
        XCTAssertFalse(judge.observe(fedEndMS: 40_000, resultEndMS: 0, nowMS: 20_000))
        XCTAssertTrue(judge.observe(fedEndMS: 50_000, resultEndMS: 0, nowMS: 30_000))
    }
}
