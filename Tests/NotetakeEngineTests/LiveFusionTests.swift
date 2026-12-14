import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 合成の結果を、確定済みのsegへの改訂にして表示へ当てる規則（`LiveFusion`）。
/// 閉じた収録の遅れた結果・待ちの上限・締め切った後の不受理は、`LiveRecordingSessionTests`が収録の単位で確かめる
final class LiveFusionTests: XCTestCase {
    private func segment(id: UUID, text: String, layer: Layer = .L1) -> Segment {
        Segment(
            id: id, session: "p", seq: 1, device: "mac", deviceName: "Mac", owner: "私", platform: .mac, source: .mic,
            input: InputDevice(name: "内蔵マイク", uid: "builtin", spatial: false), start: 1_000, end: 2_000, text: text,
            layer: layer)
    }

    private func shown(_ text: String, id: UUID) -> (reconciler: Reconciler, fusion: LiveFusion) {
        var reconciler = Reconciler()
        reconciler.apply(.segment(segment(id: id, text: text)))
        var fusion = LiveFusion()
        fusion.register(id: id, l1Text: text)
        return (reconciler, fusion)
    }

    func testFusedOutcomeBecomesAnL2RevisionOfTheSameSegmentAndResendsTheUtterance() throws {
        let id = UUID()
        var (reconciler, fusion) = shown("きょうは晴れ", id: id)

        let revision = try XCTUnwrap(fusion.revision(id: id, outcome: .fused(text: "今日は晴れ", basis: .mixed)))
        XCTAssertEqual(revision.segment, id)
        XCTAssertEqual(revision.layer, .L2)
        XCTAssertEqual(revision.text, "今日は晴れ")
        XCTAssertEqual(revision.basis, "mixed")

        let resent = try XCTUnwrap(fusion.applied(revision, to: &reconciler))
        XCTAssertEqual(resent.id, id)
        XCTAssertEqual(resent.text, "今日は晴れ")
        XCTAssertEqual(resent.l1Text, "きょうは晴れ")
        XCTAssertEqual(resent.layer, .L2)
    }

    func testKeptOutcomeWritesTheReasonButDoesNotResendTheUtterance() throws {
        let id = UUID()
        var (reconciler, fusion) = shown("今日は晴れ", id: id)

        let revision = try XCTUnwrap(fusion.revision(id: id, outcome: .kept(reason: .failed("timeout"))))
        XCTAssertEqual(revision.layer, .L2)
        XCTAssertEqual(revision.text, "今日は晴れ")
        XCTAssertEqual(revision.kept, "failed")
        XCTAssertEqual(revision.keptDetail, "timeout")

        XCTAssertNil(fusion.applied(revision, to: &reconciler))
        XCTAssertEqual(reconciler.utterances.first?.text, "今日は晴れ")
    }

    func testFusedTextEqualToTheL1TextIsNotResent() throws {
        let id = UUID()
        var (reconciler, fusion) = shown("今日は晴れ", id: id)
        let revision = try XCTUnwrap(fusion.revision(id: id, outcome: .fused(text: "今日は晴れ", basis: .speech)))
        XCTAssertNil(fusion.applied(revision, to: &reconciler))
    }

    func testUnknownOrAlreadyResolvedIdsGetNoRevision() throws {
        let id = UUID()
        var (reconciler, fusion) = shown("今日は晴れ", id: id)
        XCTAssertNil(fusion.revision(id: UUID(), outcome: .kept(reason: .dropped)))
        XCTAssertFalse(fusion.isWaiting(id: UUID()))

        let revision = try XCTUnwrap(fusion.revision(id: id, outcome: .kept(reason: .dropped)))
        _ = fusion.applied(revision, to: &reconciler)
        XCTAssertNil(fusion.revision(id: id, outcome: .kept(reason: .dropped)))
    }

    func testTheRevisionIsFoldedIntoTheSavedRecordsAsTheL2Sentence() throws {
        let id = UUID()
        var (reconciler, fusion) = shown("きょうは晴れ", id: id)
        let revision = try XCTUnwrap(fusion.revision(id: id, outcome: .fused(text: "今日は晴れ", basis: .dictation)))
        _ = fusion.applied(revision, to: &reconciler)

        let folded = Reconciler.fold([.segment(segment(id: id, text: "きょうは晴れ")), .revision(revision)])
        XCTAssertEqual(folded.map(\.text), ["今日は晴れ"])
        XCTAssertEqual(folded.first?.layer, .L2)
    }
}
