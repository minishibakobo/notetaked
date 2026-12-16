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

    func testStageTwoKeptLeavesStageOneText() {
        let rejected = FusionOutcome.kept(reason: .rejected).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3)
        XCTAssertNil(rejected.text)
        XCTAssertNil(rejected.keptDetail)
        XCTAssertEqual(rejected.kept, "rejected")

        let failed = FusionOutcome.kept(reason: .failed("timeout")).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3)
        XCTAssertNil(failed.text)
        XCTAssertEqual(failed.keptDetail, "timeout", "kept_detailはfailedの説明だけ")

        let unavailable = FusionOutcome.kept(reason: .unavailable).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3)
        XCTAssertNil(unavailable.text)
        XCTAssertEqual(unavailable.kept, "unavailable")
    }

    func testFusedOutcomeAtStageTwoStillCarriesTheFusedText() {
        let record = FusionOutcome.fused(text: "合成後", basis: .speech).revisionRecord(
            segment: id, l1Text: "一括の文", layer: .L3)
        XCTAssertEqual(record, RevisionRecord(segment: id, layer: .L3, text: "合成後", basis: "speech"))
    }

    func testLegacyLiveKeptDetailStillDecodes() throws {
        let segmentID = UUID()
        let line = """
            {"t":"revision","segment":"\(segmentID.uuidString)","layer":"L3","text":"古いライブの文","kept":"rejected","kept_detail":"live"}
            """
        let record = try NDJSON.decode(line)
        guard case .revision(let revision) = record else { return XCTFail("revisionとして読めない") }
        XCTAssertEqual(revision.kept, "rejected")
        XCTAssertEqual(revision.keptDetail, "live")

        let final = Record.segment(
            Segment(
                id: segmentID, session: "s1", seq: 1, device: "mac1", deviceName: "mac1", owner: "o", platform: .mac,
                source: .mic, input: .system, start: 0, end: 1_000, text: "一括の文", pass: .final, run: 1))
        let finalized = Record.finalized(FinalizedRecord(run: 1, device: "mac1", sources: [.mic]))
        XCTAssertEqual(Reconciler.fold([final, finalized, record]).map(\.text), ["一括の文"], "表示は一段目のまま")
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
