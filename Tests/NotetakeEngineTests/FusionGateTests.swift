import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 同時に走った呼び出しの数を数える偽のmodel。返事は門が開くまで止める
private actor OverlapProbeModel: FusionModel {
    private(set) var maxConcurrent = 0
    private(set) var requests: [FusionRequest] = []
    private var current = 0
    private var callCount = 0
    private var gateOpen = false
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var callWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func fuse(_ request: FusionRequest) async throws -> FusionReply {
        requests.append(request)
        current += 1
        callCount += 1
        maxConcurrent = max(maxConcurrent, current)
        let ready = callWaiters.filter { callCount >= $0.count }
        callWaiters.removeAll { callCount >= $0.count }
        for waiter in ready { waiter.continuation.resume() }
        if !gateOpen { await withCheckedContinuation { blocked.append($0) } }
        current -= 1
        return FusionReply(text: request.primary.text, basis: .speech)
    }

    func waitForCalls(_ count: Int) async {
        guard callCount < count else { return }
        await withCheckedContinuation { callWaiters.append((count, $0)) }
    }

    func releaseOne() {
        guard !blocked.isEmpty else { return }
        blocked.removeFirst().resume()
    }

    func openGate() {
        gateOpen = true
        let waiting = blocked
        blocked = []
        for continuation in waiting { continuation.resume() }
    }
}

/// 実行の順を記録する
private actor Journal {
    private(set) var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

final class FusionGateTests: XCTestCase {
    private func candidate(_ text: String) -> FusionCandidate {
        FusionCandidate(engine: .speech, text: text, startMS: 0, endMS: 1_000)
    }

    func testLiveAndStageTwoNeverRunTheirBodiesAtTheSameTime() async throws {
        let gate = FusionGate()
        let journal = Journal()
        async let live: Void = gate.runLive {
            await journal.add("live-start")
            try? await Task.sleep(for: .milliseconds(100))
            await journal.add("live-end")
        }
        try await Task.sleep(for: .milliseconds(20))
        async let stage: Void = gate.runStageTwo {
            await journal.add("two-start")
            await journal.add("two-end")
        }
        _ = try await (live, stage)
        let events = await journal.events
        XCTAssertEqual(events, ["live-start", "live-end", "two-start", "two-end"])
    }

    func testStageTwoWaitsWhileLiveDemandRemainsEvenBetweenLiveCalls() async throws {
        let gate = FusionGate()
        let journal = Journal()
        await gate.liveDemandAdded(2)
        let stage = Task { try await gate.runStageTwo { await journal.add("two") } }
        try await Task.sleep(for: .milliseconds(50))
        // ライブの1件目が終わっても、まだ待ち行列にライブの要求が残る間は二段目が進まない
        await gate.runLive { await journal.add("live-1") }
        await gate.liveDemandSettled()
        try await Task.sleep(for: .milliseconds(50))
        let midway = await journal.events
        XCTAssertEqual(midway, ["live-1"])
        await gate.runLive { await journal.add("live-2") }
        await gate.liveDemandSettled()
        try await stage.value
        let events = await journal.events
        XCTAssertEqual(events, ["live-1", "live-2", "two"])
    }

    func testLiveWaitingBeatsStageTwoWaiting() async throws {
        let gate = FusionGate()
        let journal = Journal()
        let holder = Task { await gate.runLive { try? await Task.sleep(for: .milliseconds(100)) } }
        try await Task.sleep(for: .milliseconds(20))
        let stage = Task { try await gate.runStageTwo { await journal.add("two") } }
        try await Task.sleep(for: .milliseconds(20))
        let live = Task { await gate.runLive { await journal.add("live") } }
        await holder.value
        await live.value
        try await stage.value
        let events = await journal.events
        XCTAssertEqual(events, ["live", "two"])
    }

    func testCancellingAWaitingStageTwoThrowsAndDoesNotBlockTheGate() async throws {
        let gate = FusionGate()
        await gate.liveDemandAdded()
        let stage = Task { try await gate.runStageTwo { 1 } }
        try await Task.sleep(for: .milliseconds(50))
        stage.cancel()
        do {
            _ = try await stage.value
            XCTFail("取り消された二段目は投げるはず")
        } catch is CancellationError {
        }
        await gate.liveDemandSettled()
        let value = try await gate.runStageTwo { 2 }
        XCTAssertEqual(value, 2)
    }

    func testLiveFusionAndStageTwoShareOneGateSoTheModelIsNeverCalledConcurrently() async throws {
        let model = OverlapProbeModel()
        let fusion = FusionService(model: { model })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try CandidatesFile.write(
            [CandidatesLine(utterance: UUID(), primary: candidate("二段目の行"))], to: url)
        let delivered = DeliveryLog()

        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: candidate("ライブの行")), priority: .mic,
            deliver: { _ in await delivered.add() })
        await model.waitForCalls(1)
        // ライブがmodelの中にいる間に二段目を始める。二段目はライブが終わるまでmodelを呼べない
        let stage = Task {
            try await StageTwoFusion.run(candidatesURL: url, fusion: fusion, glossary: Glossary(), progress: { _ in })
        }
        try await Task.sleep(for: .milliseconds(100))
        await model.openGate()
        _ = try await stage.value
        await delivered.wait(for: 1)
        let maxConcurrent = await model.maxConcurrent
        XCTAssertEqual(maxConcurrent, 1)
    }

    func testStageTwoDoesNotStartUntilTheLiveQueueIsEmpty() async throws {
        let model = OverlapProbeModel()
        let fusion = FusionService(model: { model })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try CandidatesFile.write(
            [CandidatesLine(utterance: UUID(), primary: candidate("二段目の行"))], to: url)
        let delivered = DeliveryLog()

        // ライブを2件積む。1件目がmodelの中で止まっている間に、二段目を始める
        for text in ["ライブ1", "ライブ2"] {
            await fusion.submit(
                id: UUID(), request: FusionRequest(primary: candidate(text)), priority: .mic,
                deliver: { _ in await delivered.add() })
        }
        await model.waitForCalls(1)
        let stage = Task {
            try await StageTwoFusion.run(candidatesURL: url, fusion: fusion, glossary: Glossary(), progress: { _ in })
        }
        await model.releaseOne()
        // ライブの2件目はmodelへ渡る。二段目はまだ（待ち行列が空になるまで）modelを呼べない
        await model.waitForCalls(2)
        try await Task.sleep(for: .milliseconds(100))
        let calls = await model.requests
        XCTAssertEqual(calls.map(\.primary.text), ["ライブ1", "ライブ2"])
        await model.openGate()
        _ = try await stage.value
        await delivered.wait(for: 2)
        let all = await model.requests
        XCTAssertEqual(all.map(\.primary.text), ["ライブ1", "ライブ2", "二段目の行"])
    }
}
