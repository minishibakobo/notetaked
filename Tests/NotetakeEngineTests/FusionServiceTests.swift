import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 結果の受け取りを数え、指定の件数に届くまで継続で待つ（時間では待たない）
actor DeliveryLog {
    private(set) var outcomes: [FusionOutcome] = []
    private var waiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func add(_ outcome: FusionOutcome = .kept(reason: .skipped)) {
        outcomes.append(outcome)
        let ready = waiters.filter { outcomes.count >= $0.count }
        waiters.removeAll { outcomes.count >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
    }

    func wait(for count: Int) async {
        guard outcomes.count < count else { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
}

final class FusionServiceTests: XCTestCase {
    private func candidate(_ text: String, start: Int64 = 0) -> FusionCandidate {
        FusionCandidate(engine: .speech, text: text, startMS: start, endMS: start + 1_000)
    }

    private final class ModelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: FusionModel?
        var model: FusionModel? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private final class ChunkLog: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    func testLiveStageTwoAndPolishAllWaitBehindTheSameLiveRequest() async throws {
        let model = FakeFusionModel.echo(gateOpen: false)
        let fusion = FusionService(model: { model })
        let delivered = DeliveryLog()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let candidatesURL = directory.appendingPathComponent("c.jsonl")
        try CandidatesFile.write([CandidatesLine(utterance: UUID(), primary: candidate("二段目の行"))], to: candidatesURL)
        let timedURL = directory.appendingPathComponent("p.timed.jsonl")
        let segment = Segment(
            id: UUID(), session: "p", seq: 1, device: "d", deviceName: "d", owner: "o", platform: .mac, source: .mic,
            input: .system, start: 0, end: 1_000, text: "整形の行", pass: .final, run: 1)
        let records: [Record] = [
            .session(SessionRecord(id: "p", started: 0, owner: "o")), .segment(segment),
            .finalized(FinalizedRecord(run: 1, device: "d", sources: [.mic])),
        ]
        try Data((try records.map { try NDJSON.encode($0) }.joined(separator: "\n") + "\n").utf8).write(to: timedURL)
        let chunks = ChunkLog()

        // ライブの1件がmodelの中にいる間に、二段目と整形を始める
        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: candidate("ライブの行")), priority: .mic,
            deliver: { _ in await delivered.add() })
        await model.waitForCalls(1)
        let stage = Task {
            try await StageTwoFusion.run(candidatesURL: candidatesURL, fusion: fusion, glossary: Glossary(), progress: { _ in })
        }
        let polish = Task {
            try await Polisher.polishFile(
                timedURL: timedURL, outputURL: directory.appendingPathComponent("p.polished.md"), maxCharacters: 4_000,
                timeZone: .current, fusion: fusion,
                polishChunk: { chunk, _ in
                    chunks.add()
                    return chunk.body.map { (speaker: $0.speaker, text: $0.text) }
                }, progress: { _, _ in }, log: { _ in })
        }
        try await Task.sleep(for: .milliseconds(150))

        let whileLiveRuns = await model.requests.map(\.primary.text)
        XCTAssertEqual(whileLiveRuns, ["ライブの行"], "二段目はライブが終わるまでmodelを呼ばない")
        XCTAssertEqual(chunks.value, 0, "整形もライブが終わるまで進まない")

        await model.openGate()
        _ = try await stage.value
        _ = try await polish.value
        await delivered.wait(for: 1)
        let afterwards = await model.requests.map(\.primary.text)
        XCTAssertEqual(afterwards, ["ライブの行", "二段目の行"])
        XCTAssertGreaterThan(chunks.value, 0)
    }

    func testWithoutAModelLiveRequestsAreKeptAndOnceTheModelAppearsLaterRequestsAreFused() async throws {
        let box = ModelBox()
        let fusion = FusionService(model: { box.model })
        let delivered = DeliveryLog()
        let unavailable = await fusion.modelAvailable()
        XCTAssertFalse(unavailable)

        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: candidate("前の文")), priority: .mic,
            deliver: { outcome in await delivered.add(outcome) })
        await delivered.wait(for: 1)

        box.model = FakeFusionModel { _ in FusionReply(text: "後の文。", basis: .speech) }
        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: candidate("後の文", start: 2_000)), priority: .mic,
            deliver: { outcome in await delivered.add(outcome) })
        await delivered.wait(for: 2)

        let outcomes = await delivered.outcomes
        XCTAssertEqual(outcomes, [.kept(reason: .unavailable), .fused(text: "後の文。", basis: .speech)])
        let available = await fusion.modelAvailable()
        XCTAssertTrue(available)
    }

    func testTheModelAppearingLaterAlsoServesStageTwoThroughTheSameService() async throws {
        let box = ModelBox()
        let fusion = FusionService(model: { box.model })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let id = UUID()
        try CandidatesFile.write([CandidatesLine(utterance: id, primary: candidate("二段目の行"))], to: url)

        let before = try await StageTwoFusion.run(candidatesURL: url, fusion: fusion, glossary: Glossary(), progress: { _ in })
        XCTAssertEqual(before[id], .kept(reason: .unavailable))

        box.model = FakeFusionModel.echo()
        let after = try await StageTwoFusion.run(candidatesURL: url, fusion: fusion, glossary: Glossary(), progress: { _ in })
        XCTAssertEqual(after[id], .fused(text: "二段目の行", basis: .speech))
    }

    func testTheLiveContextOfThePrecedingFiveUtterancesContinuesAcrossRecordings() async throws {
        let model = FakeFusionModel { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let fusion = FusionService(model: { model })
        let delivered = DeliveryLog()

        // 3件ずつ、別の収録（別のdeliver）として提出する。区切りの後も文脈は続く
        for index in 0..<6 {
            await fusion.submit(
                id: UUID(), request: FusionRequest(primary: candidate("文\(index)", start: Int64(index) * 5_000)),
                priority: .mic, deliver: { outcome in await delivered.add(outcome) })
            await delivered.wait(for: index + 1)
        }

        let requests = await model.requests
        XCTAssertEqual(requests[3].context, ["文0。", "文1。", "文2。"], "区切りの後の最初の要求も、直前の発話を文脈に持つ")
        XCTAssertEqual(requests[5].context, ["文0。", "文1。", "文2。", "文3。", "文4。"])
    }

    func testForgottenRequestsAreWithdrawnFromTheQueueAndNeverReachTheModel() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let fusion = FusionService(model: { model })
        let delivered = DeliveryLog()
        let held = UUID()
        let abandoned = [UUID(), UUID()]

        // 1件がmodelの中にいる間に、閉じた収録の要求が2件待ち行列に残る
        await fusion.submit(
            id: held, request: FusionRequest(primary: candidate("modelの中")), priority: .mic,
            deliver: { _ in await delivered.add() })
        await model.waitForCalls(1)
        for (index, id) in abandoned.enumerated() {
            await fusion.submit(
                id: id, request: FusionRequest(primary: candidate("取り下げる\(index)", start: Int64(index + 1) * 5_000)),
                priority: .mic, deliver: { _ in await delivered.add() })
        }
        await fusion.forget(abandoned)
        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: candidate("次の収録", start: 20_000)), priority: .mic,
            deliver: { _ in await delivered.add() })
        await model.openGate()
        await delivered.wait(for: 2)
        try await Task.sleep(for: .milliseconds(100))

        let asked = await model.requests.map(\.primary.text)
        XCTAssertEqual(asked, ["modelの中", "次の収録"], "待ち行列にいた取り下げ済みの要求は、modelを呼ばない")
        let count = await delivered.outcomes.count
        XCTAssertEqual(count, 2, "取り下げた要求の結果は届かない")
    }
}
