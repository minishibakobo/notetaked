import NotetakeCore
import XCTest

@testable import NotetakeEngine

final class LiveLayerStateTests: XCTestCase {
    /// 1秒の小片をdBFSの並びで作る履歴
    private func levels(_ dbfs: [Double]) -> ChunkLevels {
        var levels = ChunkLevels()
        for (index, value) in dbfs.enumerated() {
            levels.append(startMS: Int64(index) * 1_000, endMS: Int64(index + 1) * 1_000, dbfs: value)
        }
        return levels
    }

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

    func testFastVolatileBecomesL0() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let outputs = state.fast(piece("こんに", 0, 500, final: false), nowMS: 0, levels: ChunkLevels())

        XCTAssertEqual(volatileTexts(outputs), ["こんに"])
    }

    func testFastFinalBecomesPrimaryWithSpeechEngine() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let outputs = state.fast(piece("こんにちは", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels())

        guard case .primary(_, let candidate, _) = outputs.first else { return XCTFail("primaryが先頭に出る: \(outputs)") }
        XCTAssertEqual(candidate.engine, .speech)
        XCTAssertEqual(candidate.text, "こんにちは")
        XCTAssertEqual(candidate.endMS, 1_000)
    }

    func testNewerVolatileOfEitherEngineIsShown() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let fromFast = state.fast(piece("あ", 0, 300, final: false), nowMS: 0, levels: ChunkLevels())
        let fromDictation = state.dictation(piece("あい", 0, 400, final: false), nowMS: 10, levels: ChunkLevels())

        XCTAssertEqual(volatileTexts(fromFast), ["あ"])
        XCTAssertEqual(volatileTexts(fromDictation), ["あい"])
    }

    func testDictationVolatileEndingBeforeFinalizedRangeDoesNotRewindDisplay() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("今日は晴れ", 0, 3_000, final: true), nowMS: 0, levels: ChunkLevels())

        let stale = state.dictation(piece("今日は", 0, 2_000, final: false), nowMS: 10, levels: ChunkLevels())
        let ahead = state.dictation(piece("今日は晴れです", 0, 3_500, final: false), nowMS: 20, levels: ChunkLevels())

        XCTAssertEqual(volatileTexts(stale), [])
        XCTAssertEqual(volatileTexts(ahead), ["今日は晴れです"])
    }

    func testPrimaryWaitsForOverlappingDictationFinalThenReadyOnce() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("今日は晴れ", 0, 3_000, final: true), nowMS: 0, levels: ChunkLevels())

        let outputs = state.dictation(piece("きょうは晴れ", 100, 3_100, final: true), nowMS: 2_000, levels: ChunkLevels())
        let later = state.tick(nowMS: 9_000)

        XCTAssertEqual(readies(outputs).count, 1)
        XCTAssertEqual(readies(outputs).first?.secondaries.map(\.engine), [.dictation])
        XCTAssertEqual(readies(later).count, 0)
    }

    func testPrimaryWithoutDictationIsReadyWithEmptySecondariesAfterWait() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("無言の相手", 0, 3_000, final: true), nowMS: 0, levels: ChunkLevels())

        XCTAssertEqual(readies(state.tick(nowMS: 3_999)).count, 0)
        let ready = readies(state.tick(nowMS: 4_000))
        XCTAssertEqual(ready.count, 1)
        XCTAssertEqual(ready.first?.secondaries.count, 0)
        XCTAssertEqual(readies(state.tick(nowMS: 8_000)).count, 0)
    }

    func testPrimaryUsesDictationVolatileWhenFinalNeverComes() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.dictation(piece("きょうは", 0, 2_500, final: false), nowMS: 0, levels: ChunkLevels())
        _ = state.fast(piece("今日は", 0, 3_000, final: true), nowMS: 100, levels: ChunkLevels())

        let ready = readies(state.tick(nowMS: 4_100))

        XCTAssertEqual(ready.first?.secondaries.map(\.text), ["きょうは"])
    }

    func testDrainReleasesEveryPendingPrimaryExactlyOnce() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("一つ目", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels())
        _ = state.fast(piece("二つ目", 2_000, 3_000, final: true), nowMS: 100, levels: ChunkLevels())

        let drained = readies(state.drain())

        XCTAssertEqual(drained.map(\.primary.text), ["一つ目", "二つ目"])
        XCTAssertEqual(readies(state.drain()).count, 0)
    }

    func testVolatileOverSpanAtOrBelowTheFloorIsNotShown() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        let silent = levels([-120, -120, LiveLayerState.silenceFloorDBFS])

        let fromFast = state.fast(piece("幻", 0, 3_000, final: false), nowMS: 0, levels: silent)
        let fromDictation = state.dictation(piece("幻", 0, 3_000, final: false), nowMS: 10, levels: silent)

        XCTAssertEqual(volatileTexts(fromFast), [])
        XCTAssertEqual(volatileTexts(fromDictation), [])
    }

    func testVolatileIsShownWhenAnyChunkInTheSpanIsAboveTheFloor() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        let voiced = levels([-120, -42, -120])

        let outputs = state.fast(piece("声", 0, 3_000, final: false), nowMS: 0, levels: voiced)

        XCTAssertEqual(volatileTexts(outputs), ["声"])
    }

    func testVolatileIsShownWhenThereIsNoLevelForTheSpan() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        let outputs = state.fast(piece("音量なし", 0, 1_000, final: false), nowMS: 0, levels: ChunkLevels())

        XCTAssertEqual(volatileTexts(outputs), ["音量なし"])
    }

    func testShownVolatileIsNotRetractedWhenTheUtteranceGoesQuiet() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("話し", 0, 1_000, final: false), nowMS: 0, levels: levels([-40]))

        let quiet = levels([-40, -120, -120])
        let grown = state.fast(piece("話しています", 0, 3_000, final: false), nowMS: 10, levels: quiet)

        XCTAssertEqual(volatileTexts(grown), ["話しています"])
    }

    func testHysteresisEndsAtFinalSoNextSilentUtteranceIsHidden() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("話し", 0, 1_000, final: false), nowMS: 0, levels: levels([-40]))
        _ = state.fast(piece("話した", 0, 1_000, final: true), nowMS: 10, levels: levels([-40]))

        let silent = levels([-40, -120, -120, -120])
        let next = state.fast(piece("幻", 2_000, 4_000, final: false), nowMS: 20, levels: silent)

        XCTAssertEqual(volatileTexts(next), [])
    }

    func testSuppressedVolatileDoesNotAffectFinalAndCandidates() {
        var state = LiveLayerState(primaryWaitMS: 0)
        let silent = levels([-120, -120])
        _ = state.fast(piece("幻", 0, 2_000, final: false), nowMS: 0, levels: silent)

        let outputs = state.fast(piece("幻の確定", 0, 2_000, final: true), nowMS: 10, levels: silent)

        guard case .primary(_, let candidate, _) = outputs.first else { return XCTFail("primaryが先頭に出る: \(outputs)") }
        XCTAssertEqual(candidate.text, "幻の確定")
        XCTAssertEqual(readies(outputs).count, 1)
    }

    func testEmptyFinalAlsoEndsTheShownUtterance() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("話し", 0, 1_000, final: false), nowMS: 0, levels: levels([-40]))
        _ = state.fast(piece("", 0, 1_000, final: true), nowMS: 10, levels: levels([-40]))

        let silent = levels([-40, -120, -120])
        let next = state.fast(piece("幻", 1_000, 3_000, final: false), nowMS: 20, levels: silent)

        XCTAssertEqual(volatileTexts(next), [])
    }

    // MARK: - 速報Sと確定S（precise: true）

    private func primaryTexts(_ outputs: [LiveLayerOutput]) -> [String] {
        outputs.compactMap { if case .primary(_, let candidate, _) = $0 { candidate.text } else { nil } }
    }

    func testFastFinalsAccumulateIntoVolatileUntilPreciseCovers() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)
        _ = state.fast(piece("あ", 0, 1_000, final: true), nowMS: 1_000, levels: ChunkLevels())
        _ = state.fast(piece("い", 1_000, 2_000, final: true), nowMS: 2_000, levels: ChunkLevels())
        let shown = state.fast(piece("う", 2_000, 2_500, final: false), nowMS: 2_100, levels: ChunkLevels())

        let covered = state.precise(piece("あい", 0, 1_500, final: true), nowMS: 7_000)

        XCTAssertEqual(volatileTexts(shown), ["あいう"])
        XCTAssertEqual(primaryTexts(covered), ["あい"])
        XCTAssertEqual(volatileTexts(covered), ["う"])
    }

    func testPreciseFinalArrivingBeforeFastFinalStillRemovesIt() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)
        _ = state.precise(piece("確定", 0, 2_000, final: true), nowMS: 7_000)

        let late = state.fast(piece("速報", 500, 1_500, final: true), nowMS: 7_100, levels: ChunkLevels())

        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 7_100))
        XCTAssertEqual(volatileTexts(late), [])
    }

    func testFastFinalBeyondPreciseFrontierIsWithdrawnWhenFrontierPasses() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)
        _ = state.fast(piece("速報", 3_000, 4_000, final: true), nowMS: 4_000, levels: ChunkLevels())

        let outputs = state.precise(piece("確定", 5_000, 6_000, final: true), nowMS: 12_000)

        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 12_000))
        XCTAssertEqual(volatileTexts(outputs), [""])
    }

    func testPreciseLostPromotesUncoveredFastFinalsOnce() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)
        _ = state.fast(piece("一つ目", 0, 1_000, final: true), nowMS: 1_000, levels: ChunkLevels())
        _ = state.fast(piece("二つ目", 1_000, 2_000, final: true), nowMS: 2_000, levels: ChunkLevels())

        let promoted = state.preciseLost(nowMS: 3_000)
        let again = state.preciseLost(nowMS: 3_100)
        let after = state.fast(piece("降格後", 3_000, 4_000, final: true), nowMS: 4_000, levels: ChunkLevels())

        XCTAssertEqual(primaryTexts(promoted), ["一つ目", "二つ目"])
        XCTAssertEqual(primaryTexts(again), [])
        XCTAssertEqual(primaryTexts(after), ["降格後"])
        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 4_000))
    }

    func testSilentFastFinalIsNotQueued() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)

        let outputs = state.fast(
            piece("幻", 0, 2_000, final: true), nowMS: 2_000,
            levels: levels([-120, LiveLayerState.silenceFloorDBFS]))

        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 2_000))
        XCTAssertEqual(volatileTexts(outputs), [])
    }

    func testDictationVolatileIsNotShownWhenPrecise() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)

        let outputs = state.dictation(piece("きょうは", 0, 2_000, final: false), nowMS: 0, levels: ChunkLevels())

        XCTAssertEqual(volatileTexts(outputs), [])
    }

    func testOldestUncoveredFastAge() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)
        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 26_000))

        _ = state.fast(piece("速報", 0, 1_000, final: true), nowMS: 1_000, levels: ChunkLevels())

        XCTAssertEqual(state.oldestUncoveredFastAgeMS(nowMS: 26_000), 25_000)
    }

    func testWithoutPreciseFastFinalIsPrimary() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: false)

        let outputs = state.fast(piece("速報", 0, 1_000, final: true), nowMS: 1_000, levels: ChunkLevels())

        XCTAssertEqual(primaryTexts(outputs), ["速報"])
        XCTAssertNil(state.oldestUncoveredFastAgeMS(nowMS: 1_000))
    }

    func testPreciseFinalIsPrimaryAndFeedsTheAligner() {
        var state = LiveLayerState(primaryWaitMS: 0, precise: true)

        let outputs = state.precise(piece("確定", 0, 1_000, final: true), nowMS: 7_000)

        XCTAssertEqual(primaryTexts(outputs), ["確定"])
        XCTAssertEqual(readies(outputs).map(\.primary.text), ["確定"])
    }

    func testPreciseVolatileIsIgnored() {
        var state = LiveLayerState(primaryWaitMS: 4_000, precise: true)

        XCTAssertTrue(state.precise(piece("暫定", 0, 1_000, final: false), nowMS: 1_000).isEmpty)
    }

    func testChunkLevelsKeepOnlyTheRecentWindow() {
        var history = ChunkLevels()
        history.append(startMS: 0, endMS: 1_000, dbfs: -20)
        history.append(startMS: 200_000, endMS: 201_000, dbfs: -90)

        XCTAssertNil(history.maxDBFS(fromMS: 0, toMS: 1_000))
        XCTAssertEqual(history.maxDBFS(fromMS: 200_000, toMS: 201_000), -90)
    }

    func testEmptyTextProducesNothing() {
        var state = LiveLayerState(primaryWaitMS: 4_000)

        XCTAssertTrue(state.fast(piece("", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels()).isEmpty)
        XCTAssertTrue(state.dictation(piece("", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels()).isEmpty)
        XCTAssertTrue(state.drain().isEmpty)
    }

    func testDictationLostReleasesWaitingPrimaryAndStopsWaitingForLaterOnes() {
        var state = LiveLayerState(primaryWaitMS: 4_000)
        _ = state.fast(piece("待っている", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels())

        let released = readies(state.dictationLost(nowMS: 100))
        let later = readies(state.fast(piece("降格後", 2_000, 3_000, final: true), nowMS: 200, levels: ChunkLevels()))

        XCTAssertEqual(released.map(\.primary.text), ["待っている"])
        XCTAssertEqual(later.map(\.primary.text), ["降格後"])
    }

    func testSingleModeReleasesPrimaryImmediately() {
        var state = LiveLayerState(primaryWaitMS: 0)

        let outputs = state.fast(piece("Sだけ", 0, 1_000, final: true), nowMS: 0, levels: ChunkLevels())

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
