import NotetakeCore
import XCTest

@testable import NotetakeEngine

final class FusionRecordTests: XCTestCase {
    private let id = UUID()

    func testFusedOutcomeBecomesL2RevisionWithBasis() {
        let record = FusionOutcome.fused(text: "合成後の文", basis: .mixed).revisionRecord(segment: id, l1Text: "確定文")
        XCTAssertEqual(record, RevisionRecord(segment: id, layer: .L2, text: "合成後の文", basis: "mixed"))
    }

    func testKeptOutcomeKeepsL1TextAndRecordsReason() {
        let cases: [(KeptReason, String)] = [
            (.unavailable, "unavailable"), (.failed("timeout"), "failed"), (.rejected, "rejected"),
            (.dropped, "dropped"), (.skipped, "skipped"),
        ]
        for (reason, expected) in cases {
            let record = FusionOutcome.kept(reason: reason).revisionRecord(segment: id, l1Text: "確定文")
            let detail: String? = reason == .failed("timeout") ? "timeout" : nil
            XCTAssertEqual(
                record, RevisionRecord(segment: id, layer: .L2, text: "確定文", kept: expected, keptDetail: detail))
        }
    }

    func testRevisionLayerFollowsTheCaller() {
        let record = FusionOutcome.fused(text: "合成後", basis: .speech).revisionRecord(
            segment: id, l1Text: "確定文", layer: .L3)
        XCTAssertEqual(record, RevisionRecord(segment: id, layer: .L3, text: "合成後", basis: "speech"))
    }

    func testKeptOutcomeWithALiveFallbackUsesTheLiveSentenceAndMarksItInTheDetail() {
        let record = FusionOutcome.kept(reason: .failed("timeout")).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3, liveFallback: "ライブの文")
        XCTAssertEqual(
            record, RevisionRecord(segment: id, layer: .L3, text: "ライブの文", kept: "failed", keptDetail: "live"))
    }

    func testUnavailableOutcomeKeepsTheBatchSentenceEvenWithALiveFallback() {
        let record = FusionOutcome.kept(reason: .unavailable).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3, liveFallback: "ライブの文")
        XCTAssertEqual(record, RevisionRecord(segment: id, layer: .L3, text: "一括の文", kept: "unavailable"))
    }

    func testFusedOutcomeIgnoresTheLiveFallback() {
        let record = FusionOutcome.fused(text: "合成後", basis: .speech).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3, liveFallback: "ライブの文")
        XCTAssertEqual(record, RevisionRecord(segment: id, layer: .L3, text: "合成後", basis: "speech"))
    }

    func testOutcomeRoundTripsThroughCandidateFusion() {
        let outcomes: [FusionOutcome] = [
            .fused(text: "文", basis: .dictation), .kept(reason: .unavailable), .kept(reason: .failed("説明: x")),
            .kept(reason: .rejected), .kept(reason: .dropped), .kept(reason: .skipped),
        ]
        for outcome in outcomes {
            XCTAssertEqual(FusionOutcome(outcome.candidateFusion), outcome)
        }
        XCTAssertNil(FusionOutcome(CandidateFusion()))
        XCTAssertNil(FusionOutcome(CandidateFusion(kept: "unknown")))
    }
}
