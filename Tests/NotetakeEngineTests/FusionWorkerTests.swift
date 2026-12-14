import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 呼ばれた要求を記録し、門が閉じている間は返事を止める偽のmodel。止める・進めるは継続で行い、時間では待たない
actor FakeFusionModel: FusionModel {
    private(set) var requests: [FusionRequest] = []
    private let handler: @Sendable (FusionRequest) throws -> FusionReply
    private var gateOpen: Bool
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var callWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    init(gateOpen: Bool = true, handler: @escaping @Sendable (FusionRequest) throws -> FusionReply) {
        self.gateOpen = gateOpen
        self.handler = handler
    }

    /// 要求の本文をそのまま返す
    static func echo(gateOpen: Bool = true) -> FakeFusionModel {
        FakeFusionModel(gateOpen: gateOpen) { FusionReply(text: $0.primary.text, basis: .speech) }
    }

    func fuse(_ request: FusionRequest) async throws -> FusionReply {
        requests.append(request)
        let ready = callWaiters.filter { requests.count >= $0.count }
        callWaiters.removeAll { requests.count >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
        if !gateOpen {
            await withCheckedContinuation { blocked.append($0) }
        }
        return try handler(request)
    }

    func waitForCalls(_ count: Int) async {
        guard requests.count < count else { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }

    func openGate() {
        gateOpen = true
        let waiting = blocked
        blocked = []
        for continuation in waiting { continuation.resume() }
    }
}

final class FusionWorkerTests: XCTestCase {
    private struct Boom: Error {}

    private func candidate(_ text: String, engine: FusionCandidate.Engine = .speech, startMS: Int64 = 0)
        -> FusionCandidate
    {
        FusionCandidate(engine: engine, text: text, startMS: startMS, endMS: startMS + 3_000)
    }

    private func request(_ text: String, secondary: String? = nil, glossary: [String] = [], startMS: Int64 = 0)
        -> FusionRequest
    {
        FusionRequest(
            primary: candidate(text, startMS: startMS),
            secondaries: secondary.map { [candidate($0, engine: .dictation, startMS: startMS)] } ?? [],
            context: ["呼び出し側の文脈（上書きされる）"], glossary: glossary)
    }

    private typealias Collected = [(id: UUID, outcome: FusionOutcome)]

    private func collect(_ worker: FusionWorker) -> Task<Collected, Never> {
        Task {
            var collected: Collected = []
            for await item in worker.outcomes { collected.append(item) }
            return collected
        }
    }

    func testAcceptedOutputBecomesFusedWithBasis() async {
        let model = FakeFusionModel { _ in FusionReply(text: "今日は晴れです。", basis: .mixed) }
        let worker = FusionWorker(model: model)
        let collected = collect(worker)
        let id = UUID()

        await worker.submit(id: id, request: request("今日は晴れです", secondary: "きょうは晴れです"), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.map(\.id), [id])
        XCTAssertEqual(outcomes.first?.outcome, .fused(text: "今日は晴れです。", basis: .mixed))
    }

    func testOutputWithContentNotInCandidatesIsRejected() async {
        let model = FakeFusionModel { _ in FusionReply(text: "明日は大雨になるでしょう", basis: .speech) }
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("今日は晴れです"), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.first?.outcome, .kept(reason: .rejected))
    }

    func testGlossaryTermInventedWhereTheCandidatesHaveNoSoundIsRejected() async {
        let model = FakeFusionModel { _ in FusionReply(text: "今日は晴れですnotetaked", basis: .speech) }
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("今日は晴れです", glossary: ["notetaked"]), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.first?.outcome, .kept(reason: .rejected))
    }

    func testModelFailureIsKeptAsFailedWithDescription() async {
        let model = FakeFusionModel { _ in throw Boom() }
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("今日は晴れです"), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        guard case .kept(.failed(let description)) = outcomes.first?.outcome else {
            return XCTFail("failedになる: \(String(describing: outcomes.first?.outcome))")
        }
        XCTAssertFalse(description.isEmpty)
    }

    func testWithoutModelEveryRequestIsKeptAsUnavailable() async {
        let worker = FusionWorker(model: nil)
        let collected = collect(worker)
        let ids = [UUID(), UUID(), UUID(), UUID(), UUID()]

        for id in ids { await worker.submit(id: id, request: request("今日は晴れです"), priority: .watch) }
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.map(\.id), ids)
        XCTAssertTrue(outcomes.allSatisfy { $0.outcome == .kept(reason: .unavailable) })
    }

    func testEmptyOrSingleCharacterCandidatesSkipTheModel() async {
        let model = FakeFusionModel.echo()
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("あ", secondary: ""), priority: .mic)
        await worker.submit(id: UUID(), request: request("  ", secondary: " あ "), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        let calls = await model.requests
        XCTAssertEqual(outcomes.map(\.outcome), [.kept(reason: .skipped), .kept(reason: .skipped)])
        XCTAssertTrue(calls.isEmpty)
    }

    func testSlowModelDropsOldestWaitingRequestAndProcessesTheRestInOrder() async {
        let model = FakeFusionModel.echo(gateOpen: false)
        let worker = FusionWorker(model: model, capacity: 3)
        let collected = collect(worker)
        let ids = (0..<5).map { _ in UUID() }
        let texts = ["一件目です", "二件目です", "三件目です", "四件目です", "五件目です"]

        await worker.submit(id: ids[0], request: request(texts[0]), priority: .mic)
        await model.waitForCalls(1)
        for index in 1..<5 { await worker.submit(id: ids[index], request: request(texts[index]), priority: .mic) }
        await model.openGate()
        await worker.finish()

        let outcomes = await collected.value
        let calls = await model.requests.map(\.primary.text)
        let dropped = outcomes.filter { $0.outcome == .kept(reason: .dropped) }.map(\.id)
        XCTAssertEqual(dropped, [ids[1]], "処理中の1件は数えず、待っている4件のうち最古が溢れる")
        XCTAssertEqual(calls, [texts[0], texts[2], texts[3], texts[4]])
        XCTAssertEqual(outcomes.count, 5)
        let fused = outcomes.filter { if case .fused = $0.outcome { true } else { false } }.map(\.id)
        XCTAssertEqual(fused, [ids[0], ids[2], ids[3], ids[4]])
    }

    func testMicRequestIsProcessedBeforeWatchRequest() async {
        let model = FakeFusionModel.echo(gateOpen: false)
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("先に始まった要求です"), priority: .watch)
        await model.waitForCalls(1)
        await worker.submit(id: UUID(), request: request("watchの要求です"), priority: .watch)
        await worker.submit(id: UUID(), request: request("micの要求です"), priority: .mic)
        await model.openGate()
        await worker.finish()
        _ = await collected.value

        let calls = await model.requests.map(\.primary.text)
        XCTAssertEqual(calls, ["先に始まった要求です", "micの要求です", "watchの要求です"])
    }

    func testContextIsThePreviousOutcomeSentencesUpToFiveOldestFirst() async {
        // 偶数件目はmodelが不採用の出力を返す（.kept(.rejected)はprimaryの文を文脈に積む）
        let model = FakeFusionModel { request in
            request.primary.text.hasSuffix("2です") || request.primary.text.hasSuffix("4です")
                ? FusionReply(text: "全く別の内容の文です", basis: .speech)
                : FusionReply(text: request.primary.text + "。", basis: .speech)
        }
        let worker = FusionWorker(model: model)
        var results = worker.outcomes.makeAsyncIterator()

        for number in 1...7 {
            await worker.submit(id: UUID(), request: request("発話\(number)です"), priority: .mic)
            // 結果が出る時には履歴へ積み終えているので、次の要求はその文脈を受ける
            _ = await results.next()
        }
        await worker.finish()

        let contexts = await model.requests.map(\.context)
        XCTAssertEqual(contexts[0], [], "呼び出し側の文脈は使わない")
        XCTAssertEqual(contexts[1], ["発話1です。"])
        XCTAssertEqual(contexts[2], ["発話1です。", "発話2です"])
        XCTAssertEqual(contexts[6], ["発話2です", "発話3です。", "発話4です", "発話5です。", "発話6です。"])
    }

    func testDroppedRequestEntersContextAtItsChronologicalPosition() async {
        let model = FakeFusionModel.echo(gateOpen: false)
        let worker = FusionWorker(model: model, capacity: 1)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("処理中の発話です", startMS: 0), priority: .mic)
        await model.waitForCalls(1)
        await worker.submit(id: UUID(), request: request("溢れる発話です", startMS: 4_000), priority: .mic)
        await worker.submit(id: UUID(), request: request("残る発話です", startMS: 8_000), priority: .mic)
        await model.openGate()
        await worker.finish()
        _ = await collected.value

        let contexts = await model.requests.map(\.context)
        XCTAssertEqual(contexts.last, ["処理中の発話です", "溢れる発話です"], "到着順（溢れた方が先）でなく時系列")
    }

    func testContextIsOrderedByStartTimeEvenWhenAnEarlierUtteranceFinishesLater() async {
        let model = FakeFusionModel.echo()
        let worker = FusionWorker(model: model)
        var results = worker.outcomes.makeAsyncIterator()

        await worker.submit(id: UUID(), request: request("後の発話です", startMS: 10_000), priority: .mic)
        _ = await results.next()
        await worker.submit(id: UUID(), request: request("先の発話です", startMS: 2_000), priority: .watch)
        _ = await results.next()
        await worker.submit(id: UUID(), request: request("三つ目の発話です", startMS: 20_000), priority: .mic)
        _ = await results.next()
        await worker.finish()

        let contexts = await model.requests.map(\.context)
        XCTAssertEqual(contexts[2], ["先の発話です", "後の発話です"])
    }

    func testModelThatNeverRespondsTimesOutAndFinishReturns() async {
        let model = FakeFusionModel.echo(gateOpen: false)
        let worker = FusionWorker(model: model, timeout: .milliseconds(50))
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("応答が無い発話です"), priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.map(\.outcome), [.kept(reason: .failed("timeout"))])
        await model.openGate()
    }

    func testEmptyPrimaryIsNotAddedToContext() async {
        let model = FakeFusionModel.echo()
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request(""), priority: .mic)
        await worker.submit(id: UUID(), request: request("二つ目の発話です"), priority: .mic)
        await worker.finish()
        _ = await collected.value

        let contexts = await model.requests.map(\.context)
        XCTAssertEqual(contexts, [[]])
    }

    func testFinishProcessesEverythingThenClosesOutcomesAndIgnoresLaterSubmits() async {
        let model = FakeFusionModel.echo()
        let worker = FusionWorker(model: model)
        let collected = collect(worker)

        await worker.submit(id: UUID(), request: request("最後まで処理する発話です"), priority: .mic)
        await worker.finish()
        await worker.submit(id: UUID(), request: request("finishの後の発話です"), priority: .mic)

        let outcomes = await collected.value
        let calls = await model.requests.map(\.primary.text)
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(calls, ["最後まで処理する発話です"])
    }

    func testFinishWithNothingSubmittedClosesTheStream() async {
        let worker = FusionWorker(model: FakeFusionModel.echo())
        let collected = collect(worker)

        await worker.finish()

        let outcomes = await collected.value
        XCTAssertTrue(outcomes.isEmpty)
    }
}
