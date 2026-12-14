import Foundation
import NotetakeCore
import NotetakeEngine
import Testing

@testable import notetaked

@Suite struct EvalRowTests {
    private let rows = [
        EvalRow(fixture: "plain", layer: "live-L1", cer: 0.25, firstTextMS: 1200, finalLagMS: 800),
        EvalRow(fixture: "plain", layer: "batch-L3", cer: 0, firstTextMS: nil, finalLagMS: nil),
    ]

    private static let liveResult = EvalAudio.LiveResult(
        l1Text: "あ", l2Text: "あ", firstTextMS: 900, finalLagMS: 100, firstFusedMS: 1500, fusedLagMS: 700,
        firstVolatileMS: 800, volatileCount: 3, utterances: [])
    private static let batchResult = EvalAudio.BatchResult(
        stageOneText: "あ", stageTwoText: "あ", stageTwoLiveText: "あ")

    @Test func tsvHasSixTabSeparatedColumnsAndDashForMissingValues() throws {
        let text = try EvalRow.render(rows, json: false)
        #expect(text == "plain\tlive-L1\t0.2500\t1200\t800\t-\nplain\tbatch-L3\t0.0000\t-\t-\t-")
    }

    @Test func layerWithoutTextHasNoCERAndKeepsTheEmptyReferenceCount() throws {
        let row = EvalRow(
            fixture: "silence", layer: "live-L0", cer: nil, firstTextMS: 8700, finalLagMS: nil, emptyRefVolatileCount: 4)
        #expect(try EvalRow.render([row], json: false) == "silence\tlive-L0\t-\t8700\t-\t4")
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(try EvalRow.render([row], json: true).utf8)) as? [[String: Any]])
        #expect(decoded[0]["cer"] is NSNull)
        #expect(decoded[0]["emptyRefVolatileCount"] as? Int == 4)
    }

    @Test func oneRunMakesSixLayersAndCountsVolatilesOnlyWhenTheReferenceIsEmpty() {
        let empty = Eval.rows(name: "silence", reference: "", live: Self.liveResult, batch: Self.batchResult)
        #expect(
            empty.map(\.layer) == ["live-L0", "live-L1", "live-L2", "batch-L3-stage1", "batch-L3", "batch-L3-live"])
        #expect(empty[0].firstTextMS == 800)
        #expect(empty[0].cer == nil)
        #expect(empty[0].emptyRefVolatileCount == 3)
        #expect(empty.dropFirst().allSatisfy { $0.emptyRefVolatileCount == nil })

        let spoken = Eval.rows(name: "plain", reference: "あ", live: Self.liveResult, batch: Self.batchResult)
        #expect(spoken[0].emptyRefVolatileCount == nil)
        #expect(spoken[1].cer == 0)
    }

    private static func batch(_ stageOne: String, _ outcome: FusionOutcome?, start: Int = 0, end: Int = 1_000)
        -> BatchUtterance
    {
        BatchUtterance(startMS: start, endMS: end, stageOneText: stageOne, outcome: outcome)
    }

    @Test func aKeptBatchUtteranceFallsBackToTheMatchingLiveSentenceAndAFusedOneDoesNot() {
        let live = [
            LiveUtterance(startMS: 0, endMS: 1_000, l1Text: "ライブ一L1", l2Text: "ライブ一"),
            LiveUtterance(startMS: 1_000, endMS: 2_000, l1Text: "ライブ二L1", l2Text: nil),
            LiveUtterance(startMS: 2_000, endMS: 3_000, l1Text: "ライブ三", l2Text: "ライブ三"),
        ]
        let batch = [
            Self.batch("一括一", .kept(reason: .rejected), start: 0, end: 1_000),
            Self.batch("一括二", .kept(reason: .failed("x")), start: 1_000, end: 2_000),
            Self.batch("一括三", .fused(text: "合成三", basis: .speech), start: 2_000, end: 3_000),
        ]
        #expect(LiveAwareStageTwo.text(batch: batch, live: live) == "ライブ一ライブ二L1合成三")
    }

    @Test func withoutLiveSentencesTheLayerIsTheBatchStageTwoText() {
        let batch = [Self.batch("一括", .kept(reason: .rejected)), Self.batch("二括", nil, start: 1_000, end: 2_000)]
        #expect(LiveAwareStageTwo.text(batch: batch, live: []) == "一括二括")
    }

    @Test func aLiveSentenceSplitAcrossTwoBatchUtterancesIsNotUsed() {
        let live = [LiveUtterance(startMS: 0, endMS: 2_000, l1Text: "ライブ", l2Text: nil)]
        let batch = [
            Self.batch("前", .kept(reason: .rejected), start: 0, end: 1_000),
            Self.batch("後", .kept(reason: .rejected), start: 1_000, end: 2_000),
        ]
        #expect(LiveAwareStageTwo.text(batch: batch, live: live) == "前後")
    }

    @Test func aLiveSentenceOverTwoKeptBatchUtterancesIsSlicedByItsRuns() {
        let live = [
            LiveUtterance(
                startMS: 0, endMS: 4_000, l1Text: "前半後半", l2Text: "前半後半（合成）",
                runs: [
                    TranscriptRun(text: "前半", startMS: 0, endMS: 2_000), TranscriptRun(text: "後半", startMS: 2_000, endMS: 4_000),
                ])
        ]
        let batch = [
            Self.batch("一括一", .kept(reason: .rejected), start: 0, end: 2_000),
            Self.batch("一括二", .kept(reason: .failed("x")), start: 2_000, end: 4_000),
        ]
        #expect(LiveAwareStageTwo.text(batch: batch, live: live) == "前半後半")
    }

    @Test func aLiveSentenceOverTwoBatchUtterancesOnlyFallsBackTheKeptOnesWhenAnotherWasFusedOrUnavailable() {
        let live = [
            LiveUtterance(
                startMS: 0, endMS: 4_000, l1Text: "前半後半", l2Text: nil,
                runs: [
                    TranscriptRun(text: "前半", startMS: 0, endMS: 2_000), TranscriptRun(text: "後半", startMS: 2_000, endMS: 4_000),
                ])
        ]
        let fused = [
            Self.batch("一括一", .kept(reason: .rejected), start: 0, end: 2_000),
            Self.batch("一括二", .fused(text: "合成二", basis: .speech), start: 2_000, end: 4_000),
        ]
        let unavailable = [
            Self.batch("一括一", .kept(reason: .rejected), start: 0, end: 2_000),
            Self.batch("一括二", .kept(reason: .unavailable), start: 2_000, end: 4_000),
        ]
        // 採用された行・unavailableの行は触らず、不採用の行だけが自分の切れ端へ倒れる
        #expect(LiveAwareStageTwo.text(batch: fused, live: live) == "前半合成二")
        #expect(LiveAwareStageTwo.text(batch: unavailable, live: live) == "前半一括二")
    }

    @Test func repeatSummaryKeepsMeanMinMaxAndSkipsMissingValues() throws {
        func run(_ cer: Double, _ first: Int?) -> [EvalRow] {
            [
                EvalRow(fixture: "plain", layer: "live-L1", cer: cer, firstTextMS: first, finalLagMS: nil),
                EvalRow(fixture: "plain", layer: "batch-L3", cer: 0, firstTextMS: nil, finalLagMS: nil),
            ]
        }
        let summary = EvalSummaryRow.summarize([run(0.1, 1000), run(0.3, nil), run(0.2, 2000)])

        #expect(summary.map(\.layer) == ["live-L1", "batch-L3"])
        #expect(summary[0].runs == 3)
        let cer = try #require(summary[0].cer)
        #expect(abs(cer.mean - 0.2) < 1e-9 && cer.min == 0.1 && cer.max == 0.3)
        let first = try #require(summary[0].firstTextMS)
        #expect(first.mean == 1500 && first.min == 1000 && first.max == 2000)
        #expect(summary[0].finalLagMS == nil)
        #expect(
            try EvalSummaryRow.render(summary, json: false)
                == "plain\tlive-L1\t3\t0.2000\t0.1000\t0.3000\t1500\t1000\t2000\t-\t-\t-\t-\n"
                + "plain\tbatch-L3\t3\t0.0000\t0.0000\t0.0000\t-\t-\t-\t-\t-\t-\t-")
    }

    @Test func repeatSummaryJSONKeepsMissingStatsAsNull() throws {
        let summary = EvalSummaryRow.summarize([[EvalRow(fixture: "a", layer: "x", cer: 0, firstTextMS: nil, finalLagMS: nil)]])
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(try EvalSummaryRow.render(summary, json: true).utf8)) as? [[String: Any]])
        #expect(decoded[0]["runs"] as? Int == 1)
        #expect(decoded[0]["firstTextMS"] is NSNull)
    }

    @Test func jsonKeepsMissingTimesAsNull() throws {
        let text = try EvalRow.render(rows, json: true)
        let decoded = try #require(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(decoded.count == 2)
        #expect(decoded[0]["firstTextMS"] as? Int == 1200)
        #expect(decoded[0]["finalLagMS"] as? Int == 800)
        #expect(decoded[1]["layer"] as? String == "batch-L3")
        #expect(decoded[1]["firstTextMS"] is NSNull)
        #expect(decoded[1]["finalLagMS"] is NSNull)
    }

    @Test func negativeLagIsKeptAsIs() throws {
        let early = [EvalRow(fixture: "silence", layer: "live-L1", cer: 1, firstTextMS: 900, finalLagMS: -250)]
        #expect(try EvalRow.render(early, json: false) == "silence\tlive-L1\t1.0000\t900\t-250\t-")
    }

    @Test func diarizeRowsHaveDERSpeakerCountAndRealtimeFactor() throws {
        let row = DiarizeEvalRow(
            fixture: "conv-4-meeting", layer: "diarize:offline", der: 0.1589, speakers: 4, referenceSpeakers: 4,
            realtimeFactor: 117.34, missSeconds: 0.1, falseAlarmSeconds: 0, confusionSeconds: 8.8)
        #expect(try DiarizeEvalRow.render([row], json: false) == "conv-4-meeting\tdiarize:offline\t0.1589\t4/4\t117.3")
    }
}
