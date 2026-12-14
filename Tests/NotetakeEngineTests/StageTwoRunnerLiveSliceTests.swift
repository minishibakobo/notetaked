import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// ライブの1文が複数の確定版にまたがる収録（1対多）を、`timed.jsonl`の記録から組み立てて、二段目の倒し先を確かめる。
/// Speechは使わない
final class StageTwoRunnerLiveSliceTests: XCTestCase {
    private var directory: URL!
    private let prefix = "2026-12-14_120000-mac"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("slice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func segment(
        _ id: UUID, _ text: String, _ start: Int64, _ end: Int64, final run: Int? = nil, runs: [TranscriptRun]? = nil
    ) -> Record {
        .segment(
            Segment(
                id: id, session: prefix, seq: 1, device: "mac1", deviceName: "m", owner: "o", platform: .mac,
                source: .mic, input: .system, start: start, end: end, text: text, pass: run == nil ? nil : .final,
                run: run, layer: run == nil ? .L1 : .L3, runs: runs))
    }

    /// ライブの1文（0〜4秒）を、確定版2行（0〜2秒・2〜4秒）が受ける収録
    private func writeRecording(
        liveRuns: [TranscriptRun]?
    ) throws -> (rows: [UUID], info: CaptureSessionInfo) {
        let (live, first, second) = (UUID(), UUID(), UUID())
        let records: [Record] = [
            segment(live, "前半後半", 0, 4_000, runs: liveRuns),
            segment(first, "一括一", 0, 2_000, final: 1), segment(second, "一括二", 2_000, 4_000, final: 1),
            .finalized(FinalizedRecord(run: 1, device: "mac1", sources: [.mic])),
        ]
        let timed = try records.map { try NDJSON.encode($0) }.joined(separator: "\n") + "\n"
        try timed.write(to: SessionFiles.timedURL(prefix: prefix, directory: directory), atomically: true, encoding: .utf8)
        func candidate(_ id: UUID, _ text: String, _ start: Int64, _ end: Int64) -> CandidatesLine {
            CandidatesLine(
                utterance: id, primary: FusionCandidate(engine: .speech, text: text, startMS: start, endMS: end))
        }
        try CandidatesFile.write(
            [candidate(first, "一括一", 0, 2_000), candidate(second, "一括二", 2_000, 4_000)],
            to: SessionFiles.candidatesURL(prefix: prefix, directory: directory))
        let info = CaptureSessionInfo(outputDirectory: directory.path, device: "mac1", deviceName: "m", owner: "o")
        return ([first, second], info)
    }

    private func l3(_ rows: [UUID]) async throws -> [RevisionRecord] {
        let records = try await SessionArchive().readRecords(prefix: prefix, in: directory)
        return rows.compactMap { id in
            records.compactMap { record -> RevisionRecord? in
                if case .revision(let revision) = record, revision.layer == .L3, revision.segment == id { return revision }
                return nil
            }.last
        }
    }

    private func run(_ info: CaptureSessionInfo, model: FusionModel) async throws {
        _ = try await StageTwoRunner.run(
            prefix: prefix, info: info, archive: SessionArchive(), fusion: FusionService(model: { model }),
            glossary: { Glossary() }, timeout: .seconds(5), started: { _ in }, progress: { _ in })
    }

    /// 候補に無い内容を足す出力は作りすぎ検査で不採用になる
    private var rejectingModel: FusionModel {
        FakeFusionModel { _ in FusionReply(text: "候補のどこにも無い全く別の長い文章です", basis: .mixed) }
    }

    func testEachRowFallsBackToItsSliceOfTheLiveSentenceWhenEveryRowIsKept() async throws {
        let (rows, info) = try writeRecording(
            liveRuns: [
                TranscriptRun(text: "前", startMS: 0, endMS: 1_000), TranscriptRun(text: "半", startMS: 1_000, endMS: 2_000),
                TranscriptRun(text: "後", startMS: 2_000, endMS: 3_000), TranscriptRun(text: "半", startMS: 3_000, endMS: 4_000),
            ])

        try await run(info, model: rejectingModel)

        let revisions = try await l3(rows)
        XCTAssertEqual(revisions.map(\.text), ["前半", "後半"])
        XCTAssertEqual(revisions.map(\.kept), ["rejected", "rejected"])
        XCTAssertEqual(revisions.map(\.keptDetail), ["live", "live"])
    }

    func testRowsKeepTheBatchSentenceWhenTheLiveRecordHasNoRuns() async throws {
        let (rows, info) = try writeRecording(liveRuns: nil)

        try await run(info, model: rejectingModel)

        let revisions = try await l3(rows)
        XCTAssertEqual(revisions.map(\.text), ["一括一", "一括二"])
    }

    func testOnlyTheKeptRowFallsBackToItsSliceWhenTheOtherRowWasFused() async throws {
        let (rows, info) = try writeRecording(
            liveRuns: [TranscriptRun(text: "前半", startMS: 0, endMS: 2_000), TranscriptRun(text: "後半", startMS: 2_000, endMS: 4_000)])
        // 1行目だけ採用される（候補を言い直しただけの出力）
        let model = FakeFusionModel { request in
            request.primary.text == "一括一"
                ? FusionReply(text: "一括一。", basis: .speech)
                : FusionReply(text: "候補のどこにも無い全く別の長い文章です", basis: .mixed)
        }

        try await run(info, model: model)

        let revisions = try await l3(rows)
        XCTAssertEqual(revisions.map(\.text), ["一括一。", "後半"])
        XCTAssertEqual(revisions.map(\.keptDetail), [nil, "live"])
    }
}
