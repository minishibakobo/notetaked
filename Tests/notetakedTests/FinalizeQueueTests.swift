import Foundation
import Testing
import NotetakeCore
import NotetakeEngine
@testable import notetaked

private let deviceID = "mac1"

private extension InputDevice {
    static let test = InputDevice(name: "外部マイク", uid: "external", spatial: false)
}

private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var storedEvents: [Event] = []
    private var storedDelays: [TimeInterval] = []
    private var storedRuns: [(prefix: String, run: Int, speakers: Int?)] = []
    private var active = 0
    private(set) var maxActive = 0
    private var actualPrefixes: [String?] = []

    var events: [Event] { lock.withLock { storedEvents } }
    var delays: [TimeInterval] { lock.withLock { storedDelays } }
    var runs: [(prefix: String, run: Int, speakers: Int?)] { lock.withLock { storedRuns } }

    func add(_ event: Event) { lock.withLock { storedEvents.append(event) } }
    func addDelay(_ delay: TimeInterval) { lock.withLock { storedDelays.append(delay) } }
    func addRun(_ prefix: String, _ run: Int, _ speakers: Int?) { lock.withLock { storedRuns.append((prefix, run, speakers)) } }
    func enter() { lock.withLock { active += 1; maxActive = max(maxActive, active) } }
    func leave() { lock.withLock { active -= 1 } }
    func setActualPrefixes(_ prefixes: [String?]) { lock.withLock { actualPrefixes = prefixes } }
    func nextActualPrefix() -> String?? {
        lock.withLock { actualPrefixes.isEmpty ? nil : .some(actualPrefixes.removeFirst()) }
    }

    func states(of prefix: String) -> [FinalizePhase] {
        events.compactMap { event in
            if case .finalizeState(let state) = event, state.prefix == prefix { return state.phase }
            return nil
        }
    }

    func details(of prefix: String) -> [String?] {
        events.compactMap { event in
            if case .finalizeState(let state) = event, state.prefix == prefix { return state.detail }
            return nil
        }
    }

    func logs() -> [String] {
        events.compactMap { event in
            if case .log(let message) = event { return message }
            return nil
        }
    }

    /// keyを付けたエラーのkeyだけ（keyの無い一時表示は含めない）
    func errorKeys() -> [String] {
        events.compactMap { event in
            if case .error(_, let key?) = event { return key }
            return nil
        }
    }

    func resolvedKeys() -> [String] {
        events.compactMap { event in
            if case .resolved(let key) = event { return key }
            return nil
        }
    }

    func errors() -> [String] {
        events.compactMap { event in
            if case .error(let message, _) = event { return message }
            return nil
        }
    }
}

private struct Harness {
    let output: URL
    let rawBase: URL
    let archive = SessionArchive(timeZone: TimeZone(identifier: "UTC")!)
    let log = Log()

    init() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
        output = root.appendingPathComponent("out")
        rawBase = root.appendingPathComponent("raw")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: output.deletingLastPathComponent())
    }

    func sessionDirectory(_ prefix: String) -> URL {
        CaptureSessionPaths.sessionDirectory(prefix: prefix, baseTemporaryDirectory: rawBase)
    }

    /// 終わった収録（暫定の発話が1件）と、その生音声ディレクトリの`session.json`を用意する
    func seedSession(_ prefix: String) async throws {
        await archive.begin(prefix: prefix, in: output)
        try await archive.appendLive(.session(SessionRecord(id: prefix, started: 500, owner: "山田太郎")))
        try await archive.appendLive(
            .segment(
                Segment(
                    id: UUID(), session: prefix, seq: 1, device: deviceID, deviceName: "n", owner: "山田太郎",
                    platform: .mac, source: .mic, input: .test, start: 1_000, end: 2_000, text: "暫定の発話")))
        try await archive.endCurrent(endedMS: 9_000)
        try JSONFile.write(
            CaptureSessionInfo(outputDirectory: output.path, device: deviceID, deviceName: "山田太郎のMac", owner: "山田太郎"),
            to: CaptureSessionPaths.sessionInfoURL(sessionDirectory: sessionDirectory(prefix)))
    }

    /// 2人の話者がいる結果を、子processの代わりに書く
    func writeResult(prefix: String, run: Int, idPrefix: String = "00000000") throws {
        func utterance(_ index: Int, _ speaker: String, _ start: Int64, _ text: String) -> FinalizeUtterance {
            FinalizeUtterance(
                id: UUID(uuidString: "\(idPrefix)-0000-0000-0000-00000000000\(index)")!, speaker: speaker, start: start,
                end: start + 1_000, text: text, confidence: nil, levelDBFS: -20, input: .test)
        }
        let result = FinalizeResult(
            run: run,
            sources: [
                FinalizeSourceResult(
                    source: .mic, utterances: [utterance(1, "S1", 1_000, "一人目"), utterance(2, "S2", 5_000, "二人目")],
                    speakers: [
                        FinalizeSpeaker(local: "S1", seconds: 4, excerpt: "一人目", firstStartMS: 1_000, centroid: [1, 0]),
                        FinalizeSpeaker(local: "S2", seconds: 2, excerpt: "二人目", firstStartMS: 5_000, centroid: [0, 1]),
                    ])
            ])
        try JSONFile.write(result, to: CaptureSessionPaths.finalizeResultURL(sessionDirectory: sessionDirectory(prefix)))
    }

    /// 一段目の子processの代わりに、2系統の候補の行を書く。行は`writeResult`の2発話に対応する
    /// `staged`なら、子processと同じく次の回の候補の置き場（`candidates.next.jsonl`）へ書く
    func writeCandidates(
        prefix: String, idPrefix: String = "00000000", fused: [Int: CandidateFusion] = [:], staged: Bool = false
    ) throws {
        let lines = [(1, "一人目", Int64(1_000)), (2, "二人目", Int64(5_000))].map { index, text, start in
            CandidatesLine(
                utterance: UUID(uuidString: "\(idPrefix)-0000-0000-0000-00000000000\(index)")!,
                primary: FusionCandidate(engine: .speech, text: text, startMS: start, endMS: start + 1_000),
                secondaries: [FusionCandidate(engine: .dictation, text: text + "D", startMS: start, endMS: start + 1_000)],
                fused: fused[index])
        }
        try CandidatesFile.write(
            lines,
            to: staged
                ? SessionFiles.nextCandidatesURL(prefix: prefix, directory: output)
                : SessionFiles.candidatesURL(prefix: prefix, directory: output))
    }

    func queue(
        runChild: (@Sendable (String, Int, Int?, @escaping @Sendable (String) -> Void) async throws -> Void)? = nil,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil,
        fusionModel: @escaping @Sendable () -> FusionModel? = { nil }
    ) -> FinalizeQueue {
        let harness = self
        let log = log
        return FinalizeQueue(
            dependencies: FinalizeQueue.Dependencies(
                archive: archive, deviceID: deviceID, rawBase: rawBase,
                runChild: { directory, run, speakers, onLine in
                    let prefix = directory.lastPathComponent
                    log.addRun(prefix, run, speakers)
                    if let runChild {
                        try await runChild(prefix, run, speakers, onLine)
                    } else {
                        onLine("[DEBUG] [FluidAudio.OfflineDiarizer] noise")
                        onLine("finalize-progress mic transcribe 50")
                        onLine("finalize: 完了 run \(run)")
                        try harness.writeResult(prefix: prefix, run: run)
                    }
                },
                readActual: {
                    guard let next = log.nextActualPrefix() else { return nil }
                    return CaptureActualState(
                        pid: 1, prefix: next, sources: [], updated: Int64((Date().timeIntervalSince1970 * 1000).rounded()))
                },
                now: { Date() },
                sleep: sleep ?? { delay in
                    log.addDelay(delay)
                    try await Task.sleep(for: .milliseconds(5))
                },
                emit: { log.add($0) },
                fusion: FusionService(model: fusionModel)))
    }
}

/// 呼ばれた要求を記録する偽のmodel。`gate`が閉じている間は返事を止める
private final class ScriptedModel: FusionModel, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var open: Bool
    private let reply: @Sendable (FusionRequest) -> FusionReply

    init(open: Bool = true, reply: @escaping @Sendable (FusionRequest) -> FusionReply = {
        FusionReply(text: $0.primary.text + "。", basis: .mixed)
    }) {
        self.open = open
        self.reply = reply
    }

    var calledTexts: [String] { lock.withLock { texts } }
    func openGate() { lock.withLock { open = true } }

    func fuse(_ request: FusionRequest) async throws -> FusionReply {
        lock.withLock { texts.append(request.primary.text) }
        while !lock.withLock({ open }) { try await Task.sleep(for: .milliseconds(5)) }
        return reply(request)
    }
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<600 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func text(_ url: URL) throws -> String {
    try String(contentsOf: url, encoding: .utf8)
}

@Test func queueFinalizesAnEndedSessionAndPublishesStatesAndTheFinalizedEvent() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue()

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(harness.log.states(of: "p1") == [.waiting, .running, .running, .finalized])
    #expect(harness.log.runs.map(\.run) == [1])
    let finalized = harness.log.events.compactMap { event -> FinalizedEvent? in
        if case .finalized(let finalized) = event { return finalized }
        return nil
    }
    #expect(finalized.map(\.prefix) == ["p1"])
    #expect(finalized.first?.speakers.map(\.id) == ["s1", "s2"])
    #expect(try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output)).contains("**話者1**"))
    #expect(await queue.state(of: "p1")?.run == 1)
    #expect(harness.log.logs().contains("p1: finalize: 完了 run 1"))
    #expect(!harness.log.logs().contains { $0.contains("DEBUG") })
}

@Test func childLinesAreReflectedInOrderBeforeTheFinalizedState() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue(runChild: { prefix, run, _, onLine in
        for percent in stride(from: 5, through: 95, by: 5) {
            onLine("finalize-progress mic transcribe \(percent)")
        }
        onLine("finalize: 完了 run \(run)")
        try harness.writeResult(prefix: prefix, run: run)
    })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    let expected = stride(from: 5, through: 95, by: 5).map { "mic 文字起こし \($0)%" }
    #expect(harness.log.details(of: "p1").compactMap { $0 } == expected)
    #expect(harness.log.states(of: "p1") == [.waiting, .running] + Array(repeating: .running, count: expected.count) + [.finalized])
    let events = harness.log.events
    let completion = events.firstIndex { if case .log("p1: finalize: 完了 run 1") = $0 { return true } else { return false } }
    let finalized = events.firstIndex { if case .finalized = $0 { return true } else { return false } }
    #expect(try #require(completion) < #require(finalized))
}

@Test func queueWaitsWhileCaptureDaemonStillWritesThePrefix() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    harness.log.setActualPrefixes(["p1", "p1", "p2"])
    let queue = harness.queue()

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(harness.log.delays.count == 2)
    #expect(harness.log.runs.count == 1)
}

@Test func queueRunsOneJobAtATime() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    try await harness.seedSession("p2")
    let log = harness.log
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        log.enter()
        defer { log.leave() }
        try await Task.sleep(for: .milliseconds(40))
        try harness.writeResult(prefix: prefix, run: run)
    })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await queue.enqueue(.init(prefix: "p2", speakers: nil))
    await waitUntil { await queue.state(of: "p2")?.phase == .finalized }

    #expect(log.maxActive == 1)
    #expect(harness.log.runs.map(\.prefix) == ["p1", "p2"])
}

@Test func failuresRetryAtOneTenAndSixtyMinutesThenGiveUp() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let log = harness.log
    let queue = harness.queue(
        runChild: { _, _, _, _ in throw FinalizeProcessError.exited(status: 1, stderrTail: "model") },
        sleep: { delay in
            log.addDelay(delay)
            try await Task.sleep(for: .milliseconds(5))
        })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .gaveUp }

    #expect(log.delays.filter { $0 >= 60 } == [60, 600, 3_600])
    #expect(log.runs.count == 4)
    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 4)
    #expect(log.states(of: "p1").filter { $0 == .failed }.count == 3)
    #expect(log.errors().contains { $0.contains("諦めました") })
    #expect(log.errorKeys().contains("final.p1"))
    #expect(log.resolvedKeys().isEmpty)
    #expect(await queue.state(of: "p1")?.detail?.contains("model") == true)
}

@Test func successClearsTheFailureCount() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let calls = Counter()
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        if calls.next() == 1 { throw FinalizeProcessError.stalled(after: 300) }
        try harness.writeResult(prefix: prefix, run: run)
    })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 0)
}

@Test func theAttemptIsCountedBeforeTheChildStartsSoAKillInTheMiddleOfARunIsCounted() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let seen = Counter()
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        // 子processが走っている間に、回数が既に1になっている
        if (try? FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory(prefix))) == 1 { _ = seen.next() }
        try harness.writeResult(prefix: prefix, run: run)
    })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(seen.next() == 2, "走っている間の回数は1")
    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 0, "成功で戻る")
}

@Test func aManualRefinalizeCountsTheAttemptsAgainFromZero() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    // 自動の再試行を使い切った（確定していない）収録
    try FinalizeAttempts.write(4, sessionDirectory: harness.sessionDirectory("p1"))
    let seen = Counter()
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        if (try? FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory(prefix))) == 1 { _ = seen.next() }
        throw FinalizeProcessError.exited(status: 1, stderrTail: "x")
    })

    await queue.refinalize(prefix: "p1", speakers: nil)
    await waitUntil { await queue.state(of: "p1")?.phase == .gaveUp }

    #expect(seen.next() == 2, "手動の確定し直しの開始時の回数は、4でなく0から数えた1")
    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 0, "手動の失敗は開始前（0）へ戻す")
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@Test func manualRefinalizeUsesTheNextRunKeepsNamesAndDoesNotCountFailures() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue()
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }
    _ = try await harness.archive.renameSpeaker(
        prefix: "p1", in: harness.output, device: deviceID, id: "s1", name: "佐藤花子")

    await queue.refinalize(prefix: "p1", speakers: 2)
    await waitUntil { await queue.state(of: "p1")?.run == 2 }

    #expect(harness.log.runs.map(\.run) == [1, 2])
    #expect(harness.log.runs.last?.speakers == 2)
    #expect(try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output)).contains("**佐藤花子**"))
    #expect(harness.log.logs().contains { $0.contains("名前を引き継ぎました s1") })
    let records = try await harness.archive.readRecords(prefix: "p1", in: harness.output)
    #expect(Reconciler.fold(records).map(\.speaker) == ["佐藤花子", "話者2"])
}

@Test func manualFailureKeepsTheEarlierFinalizationAndSchedulesNothing() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let calls = Counter()
    let log = harness.log
    let queue = harness.queue(
        runChild: { prefix, run, _, _ in
            if calls.next() == 2 { throw FinalizeProcessError.exited(status: 1, stderrTail: "x") }
            try harness.writeResult(prefix: prefix, run: run)
        },
        sleep: { delay in
            log.addDelay(delay)
            try await Task.sleep(for: .milliseconds(5))
        })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    await queue.refinalize(prefix: "p1", speakers: nil)
    await waitUntil { log.errors().contains { $0.contains("確定し直しに失敗") } }
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(await queue.state(of: "p1")?.run == 1)
    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 0)
    #expect(log.delays.filter { $0 >= 60 }.isEmpty)
    #expect(log.errorKeys() == ["final.p1"])
}

@Test func finalRecoversAfterASuccessfulRefinalize() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let calls = Counter()
    let log = harness.log
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        // 自動の4回(最初と3回の再試行)は失敗し、5回目の手動の確定し直しだけ成功する
        if calls.next() <= 4 { throw FinalizeProcessError.exited(status: 1, stderrTail: "model") }
        try harness.writeResult(prefix: prefix, run: run)
    })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .gaveUp }
    #expect(log.errorKeys() == ["final.p1"])
    #expect(log.resolvedKeys().isEmpty)

    await queue.refinalize(prefix: "p1", speakers: nil)
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(log.resolvedKeys() == ["final.p1"])
}

@Test func finalErrorReportedBySessionClearsWhenTheQueueFinalizesThePrefix() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue()
    await queue.reportFailure("p1", "failed to write final: x")
    #expect(harness.log.errorKeys() == ["final.p1"])

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(harness.log.resolvedKeys() == ["final.p1"])
}

@Test func successWithoutAFailureSendsNoResolved() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue()

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(harness.log.resolvedKeys().isEmpty)
}

@Test func refinalizeWithoutRawAudioReportsAnError() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    let queue = harness.queue()

    await queue.refinalize(prefix: "gone", speakers: nil)

    #expect(harness.log.errors().contains { $0.contains("生音声が残っていません") })
    #expect(harness.log.errorKeys().isEmpty)
    #expect(await queue.state(of: "gone") == nil)
}

@Test func recoveryImportsAReadyResultWithoutRunningTheChildAndReportsGivenUpSessions() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    try harness.writeResult(prefix: "p1", run: 1)
    let queue = harness.queue()

    await queue.recover(actions: [.importResult(prefix: "p1", run: 1)], gaveUp: ["p0"])
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(harness.log.runs.isEmpty)
    #expect(await queue.state(of: "p0")?.phase == .gaveUp)
    #expect(try SpeakersFile.read(from: SpeakersFile.url(prefix: "p1", directory: harness.output))?.run == 1)
}

@Test func recoverReportsGaveUpPrefixesAsErrors() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    let queue = harness.queue()

    await queue.recover(actions: [], gaveUp: ["p"])

    #expect(harness.log.errorKeys() == ["final.p"])
    #expect(harness.log.errors() == ["p: 確定処理を諦めました（自動の再試行を使い切りました）"])
}

@Test func recoveryRenderRewritesTheFinalOfAFinalizedSession() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue()
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }
    try? FileManager.default.removeItem(at: SessionFiles.finalURL(prefix: "p1", directory: harness.output))

    await queue.recover(actions: [.render(prefix: "p1")], gaveUp: [])

    #expect(try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output)).contains("**話者1**"))
}

@Test func shutdownStopsPendingRetriesWithoutCountingTheInterruptedRun() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue(runChild: { _, _, _, _ in
        try await Task.sleep(for: .seconds(30))
    })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .running }

    await queue.shutdown()

    #expect(try FinalizeAttempts.read(sessionDirectory: harness.sessionDirectory("p1")) == 0)
    #expect(!harness.log.states(of: "p1").contains(.failed))
}

// MARK: - 二段目（発話ごとの合成）

private func stageOneChild(_ harness: Harness) -> @Sendable (String, Int, Int?, @escaping @Sendable (String) -> Void) async throws -> Void {
    { prefix, run, _, _ in
        try harness.writeResult(prefix: prefix, run: run)
        try harness.writeCandidates(prefix: prefix, staged: true)
    }
}

@Test func stageOneWritesTheUnfusedFinalAndStageTwoRewritesItWithTheFusedSentences() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let model = ScriptedModel(open: false)
    let queue = harness.queue(runChild: stageOneChild(harness), fusionModel: { model })

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { !model.calledTexts.isEmpty }

    let finalURL = SessionFiles.finalURL(prefix: "p1", directory: harness.output)
    let stageOne = try text(finalURL)
    #expect(stageOne.contains("一人目") && stageOne.contains("二人目"))
    #expect(!stageOne.contains("一人目。"))
    let unfused = try CandidatesFile.read(from: SessionFiles.candidatesURL(prefix: "p1", directory: harness.output))
    #expect(unfused.count == 2)
    #expect(unfused.allSatisfy { $0.fused == nil })

    model.openGate()
    await waitUntil { (try? text(finalURL).contains("一人目。")) == true }

    let fused = try text(finalURL)
    #expect(fused.contains("**話者1**") && fused.contains("一人目。") && fused.contains("二人目。"))
    let records = try await harness.archive.readRecords(prefix: "p1", in: harness.output)
    let revisions = records.compactMap { record -> RevisionRecord? in
        if case .revision(let revision) = record { return revision }
        return nil
    }
    #expect(revisions.map(\.layer) == [.L3, .L3])
    #expect(revisions.map(\.basis) == ["mixed", "mixed"])
    #expect(Reconciler.fold(records).map(\.layer) == [.L3, .L3])
    #expect(try CandidatesFile.read(from: SessionFiles.candidatesURL(prefix: "p1", directory: harness.output)).allSatisfy { $0.fused != nil })
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }
    #expect(await queue.state(of: "p1")?.phase == .finalized)
    #expect(harness.log.details(of: "p1").contains("合成 0%"))
}

@Test func stageTwoWithoutAModelKeepsTheFinalSentencesAndRecordsWhyInTheRevisions() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue(runChild: stageOneChild(harness))

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }

    let records = try await harness.archive.readRecords(prefix: "p1", in: harness.output)
    let revisions = records.compactMap { record -> RevisionRecord? in
        if case .revision(let revision) = record { return revision }
        return nil
    }
    #expect(revisions.map(\.kept) == ["unavailable", "unavailable"])
    #expect(revisions.map(\.text) == ["一人目", "二人目"])
    #expect(try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output)).contains("一人目"))
}

@Test func stageTwoResumesFromTheCandidatesFileWithoutCallingTheModelForFinishedLines() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    // 一段目まで取り込み済みで、1行目だけ合成の結果がある（二段目の途中で落ちた収録）
    try harness.writeResult(prefix: "p1", run: 1)
    let imported = FinalizeQueueImporter(harness: harness)
    try await imported.importFirstRun(prefix: "p1")
    try harness.writeCandidates(prefix: "p1", fused: [1: CandidateFusion(text: "一人目（前回の合成）", basis: "speech")])
    let model = ScriptedModel()
    let queue = harness.queue(fusionModel: { model })

    await queue.recover(actions: [.fuse(prefix: "p1")], gaveUp: [])
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }

    #expect(model.calledTexts == ["二人目"])
    let final = try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output))
    #expect(final.contains("一人目（前回の合成）") && final.contains("二人目。"))
}

@Test func scanFindsNoPendingFusionOnceEveryLineHasItsRevision() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let model = ScriptedModel()
    let queue = harness.queue(runChild: stageOneChild(harness), fusionModel: { model })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }
    let called = model.calledTexts

    let scanned = FinalizeRecovery.scan(rawBase: harness.rawBase)

    #expect(scanned.errors.isEmpty)
    #expect(scanned.facts.first { $0.prefix == "p1" }?.fusionPending == false)
    #expect(called == ["一人目", "二人目"])
}

@Test func recoveryScanSeesPendingFusionOfAnImportedSession() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    try harness.writeResult(prefix: "p1", run: 1)
    try await FinalizeQueueImporter(harness: harness).importFirstRun(prefix: "p1")
    try harness.writeCandidates(prefix: "p1")

    let scanned = FinalizeRecovery.scan(rawBase: harness.rawBase)

    #expect(scanned.facts.first { $0.prefix == "p1" }?.fusionPending == true)
    #expect(FinalizeRecovery.actions(facts: scanned.facts, recordingPrefix: nil) == [.fuse(prefix: "p1")])
}

@Test func aNewRunReplacesTheOldCandidatesSoTheOldLinesAreNotFused() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let model = ScriptedModel()
    let calls = Counter()
    let queue = harness.queue(
        runChild: { prefix, run, _, _ in
            // 確定し直しの2回目は、新しい発話idの結果と候補を書く
            let idPrefix = calls.next() == 1 ? "00000000" : "10000000"
            try harness.writeResult(prefix: prefix, run: run, idPrefix: idPrefix)
            try harness.writeCandidates(prefix: prefix, idPrefix: idPrefix, staged: true)
        }, fusionModel: { model })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }
    try await Task.sleep(for: .milliseconds(100))

    await queue.refinalize(prefix: "p1", speakers: nil)
    await waitUntil { model.calledTexts.count == 4 }
    await waitUntil { harness.log.logs().filter { $0.contains("合成が終わりました") }.count == 2 }

    #expect(model.calledTexts == ["一人目", "二人目", "一人目", "二人目"])
    let records = try await harness.archive.readRecords(prefix: "p1", in: harness.output)
    #expect(Reconciler.fold(records).map(\.layer) == [.L3, .L3])
}

@Test func unavailableFusionIsRetriedOnRecoveryOnlyOnceAModelIsAvailable() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let noModel = harness.queue(runChild: stageOneChild(harness))
    await noModel.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }
    await waitUntil { await noModel.state(of: "p1")?.phase == .finalized }
    let finalURL = SessionFiles.finalURL(prefix: "p1", directory: harness.output)

    // modelが無いままの回復は、何も積まず何も書かない
    let scanned = FinalizeRecovery.scan(rawBase: harness.rawBase)
    let facts = try #require(scanned.facts.first { $0.prefix == "p1" })
    #expect(!facts.fusionPending && facts.fusionRetryable)
    #expect(FinalizeRecovery.actions(facts: scanned.facts, recordingPrefix: nil, modelAvailable: await noModel.fusionAvailable()).isEmpty)
    let timedBefore = try Data(contentsOf: SessionFiles.timedURL(prefix: "p1", directory: harness.output))
    await noModel.recover(actions: [], gaveUp: [])
    #expect(try Data(contentsOf: SessionFiles.timedURL(prefix: "p1", directory: harness.output)) == timedBefore)
    #expect(!(try text(finalURL)).contains("一人目。"))

    // modelが使えるようになると、合成し直してL3の改訂を後勝ちで足す
    let model = ScriptedModel()
    let withModel = harness.queue(fusionModel: { model })
    let actions = FinalizeRecovery.actions(
        facts: scanned.facts, recordingPrefix: nil, modelAvailable: await withModel.fusionAvailable())
    #expect(actions == [.fuse(prefix: "p1")])
    await withModel.recover(actions: actions, gaveUp: [])
    await waitUntil { (try? text(finalURL).contains("一人目。")) == true }

    #expect(model.calledTexts == ["一人目", "二人目"])
    let after = FinalizeRecovery.scan(rawBase: harness.rawBase)
    #expect(after.facts.first { $0.prefix == "p1" }?.fusionRetryable == false)
}

private let firstID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
private let secondID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

@Test func aRetryThatFellBeforeTheRevisionsWereWrittenIsFinishedFromTheCandidatesWithoutTheModel() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    try harness.writeResult(prefix: "p1", run: 1)
    try await FinalizeQueueImporter(harness: harness).importFirstRun(prefix: "p1")
    // modelが無かった二段目の結果（unavailable）が`timed.jsonl`にあり、合成し直しの結果は`candidates.jsonl`にだけある
    try await harness.archive.applyRevisions(
        [
            RevisionRecord(segment: firstID, layer: .L3, text: "一人目", kept: "unavailable"),
            RevisionRecord(segment: secondID, layer: .L3, text: "二人目", kept: "unavailable"),
        ], prefix: "p1", in: harness.output)
    try harness.writeCandidates(
        prefix: "p1", fused: [1: CandidateFusion(text: "一人目。", basis: "speech"), 2: CandidateFusion(kept: "unavailable")])
    let scanned = FinalizeRecovery.scan(rawBase: harness.rawBase)
    #expect(scanned.facts.first { $0.prefix == "p1" }?.fusionPending == true)
    let model = ScriptedModel()
    let queue = harness.queue(fusionModel: { nil })

    await queue.recover(
        actions: FinalizeRecovery.actions(facts: scanned.facts, recordingPrefix: nil, modelAvailable: false), gaveUp: [])
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }

    #expect(model.calledTexts.isEmpty)
    let final = try text(SessionFiles.finalURL(prefix: "p1", directory: harness.output))
    #expect(final.contains("一人目。") && final.contains("二人目"))
    #expect(FinalizeRecovery.scan(rawBase: harness.rawBase).facts.first { $0.prefix == "p1" }?.fusionPending == false)
}

@Test func refinalizeDuringStageTwoCancelsStageTwoAndRunsFirstThenStageTwoIsQueuedAgain() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let model = ScriptedModel(open: false)
    let calls = Counter()
    let queue = harness.queue(
        runChild: { prefix, run, _, _ in
            let idPrefix = calls.next() == 1 ? "00000000" : "10000000"
            try harness.writeResult(prefix: prefix, run: run, idPrefix: idPrefix)
            try harness.writeCandidates(prefix: prefix, idPrefix: idPrefix, staged: true)
        }, fusionModel: { model })
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { !model.calledTexts.isEmpty }

    await queue.refinalize(prefix: "p1", speakers: 2)
    model.openGate()
    await waitUntil { await queue.state(of: "p1")?.run == 2 }
    await waitUntil { harness.log.logs().filter { $0.contains("合成が終わりました") }.count == 1 }

    #expect(harness.log.errors().isEmpty)
    #expect(harness.log.runs.map(\.run) == [1, 2])
    #expect(harness.log.runs.last?.speakers == 2)
    let records = try await harness.archive.readRecords(prefix: "p1", in: harness.output)
    #expect(Reconciler.fold(records).map(\.layer) == [.L3, .L3])
}

@Test func aFailedRefinalizeKeepsThePreviousRunsCandidatesAndASuccessfulOneReplacesThem() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let calls = Counter()
    let queue = harness.queue(runChild: { prefix, run, _, _ in
        let call = calls.next()
        let idPrefix = call == 1 ? "00000000" : "10000000"
        try harness.writeResult(prefix: prefix, run: run, idPrefix: idPrefix)
        try harness.writeCandidates(prefix: prefix, idPrefix: idPrefix, staged: true)
        // 確定し直しは、候補を書いた後に落ちる
        if call == 2 { throw FinalizeProcessError.exited(status: 1, stderrTail: "x") }
    })
    let candidatesURL = SessionFiles.candidatesURL(prefix: "p1", directory: harness.output)
    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }
    await waitUntil { harness.log.logs().contains { $0.contains("合成が終わりました") } }
    try await Task.sleep(for: .milliseconds(100))
    let previous = try CandidatesFile.read(from: candidatesURL)
    #expect(previous.map(\.utterance) == [firstID, secondID])

    await queue.refinalize(prefix: "p1", speakers: nil)
    await waitUntil { harness.log.errors().contains { $0.contains("確定し直しに失敗") } }

    #expect(try CandidatesFile.read(from: candidatesURL) == previous)
}

@Test func aSuccessfulRunReplacesTheCandidatesAndConsumesTheNextFile() async throws {
    let harness = Harness()
    defer { harness.cleanUp() }
    try await harness.seedSession("p1")
    let queue = harness.queue(runChild: stageOneChild(harness))

    await queue.enqueue(.init(prefix: "p1", speakers: nil))
    await waitUntil { await queue.state(of: "p1")?.phase == .finalized }

    #expect(try CandidatesFile.read(from: SessionFiles.candidatesURL(prefix: "p1", directory: harness.output)).count == 2)
    #expect(!FileManager.default.fileExists(atPath: SessionFiles.nextCandidatesURL(prefix: "p1", directory: harness.output).path))
}

private struct FinalizeQueueImporter {
    let harness: Harness

    /// 1回目の確定を、子processと一段目の取り込みだけで済ませる（二段目は走らせない）
    func importFirstRun(prefix: String) async throws {
        let info = CaptureSessionInfo(outputDirectory: harness.output.path, device: deviceID, deviceName: "n", owner: "山田太郎")
        let result = try JSONFile.read(
            FinalizeResult.self, from: CaptureSessionPaths.finalizeResultURL(sessionDirectory: harness.sessionDirectory(prefix)))!
        _ = try await harness.archive.importFinalize(result: result, info: info, prefix: prefix, receivedAt: 0)
    }
}
