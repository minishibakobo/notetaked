import NotetakeCore
import XCTest

@testable import NotetakeEngine

final class StageTwoFusionTests: XCTestCase {
    private func temporaryURL() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stage2-\(UUID().uuidString).jsonl")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func line(_ text: String, start: Int64, dictation: String? = nil, id: UUID = UUID(), fused: CandidateFusion? = nil)
        -> CandidatesLine
    {
        CandidatesLine(
            utterance: id,
            primary: FusionCandidate(engine: .speech, text: text, startMS: start, endMS: start + 1_000),
            secondaries: dictation.map { [FusionCandidate(engine: .dictation, text: $0, startMS: start, endMS: start + 1_000)] }
                ?? [],
            fused: fused)
    }

    private func run(
        _ url: URL, model: FusionModel?, only: Set<UUID>? = nil, timeout: Duration = .seconds(5)
    ) async throws -> [UUID: FusionOutcome] {
        try await StageTwoFusion.run(
            candidatesURL: url, fusion: FusionService(model: { model }), glossary: Glossary(), only: only, timeout: timeout, progress: { _ in })
    }

    func testFusesEveryLineAndAppendsTheResultToTheFile() async throws {
        let url = temporaryURL()
        let ids = [UUID(), UUID()]
        try CandidatesFile.write(
            [line("今日は晴れ", start: 0, dictation: "きょうは晴れ", id: ids[0]), line("明日は雨", start: 5_000, id: ids[1])],
            to: url)
        let model = FakeFusionModel { FusionReply(text: $0.primary.text, basis: .speech) }

        let outcomes = try await run(url, model: model)

        XCTAssertEqual(outcomes[ids[0]], .fused(text: "今日は晴れ", basis: .speech))
        XCTAssertEqual(outcomes[ids[1]], .fused(text: "明日は雨", basis: .speech))
        let saved = try CandidatesFile.read(from: url)
        XCTAssertEqual(saved.map(\.utterance), ids)
        XCTAssertEqual(saved.map(\.fused), [CandidateFusion(text: "今日は晴れ", basis: "speech"), CandidateFusion(text: "明日は雨", basis: "speech")])
    }

    func testResumeDoesNotCallTheModelForLinesThatAlreadyHaveAResult() async throws {
        let url = temporaryURL()
        let done = UUID(), todo = UUID()
        try CandidatesFile.write(
            [
                line("済み", start: 0, id: done, fused: CandidateFusion(text: "済みの合成", basis: "mixed")),
                line("これから", start: 5_000, id: todo),
            ], to: url)
        let model = FakeFusionModel.echo()

        let outcomes = try await run(url, model: model)

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["これから"])
        XCTAssertEqual(outcomes[done], .fused(text: "済みの合成", basis: .mixed))
        XCTAssertEqual(outcomes[todo], .fused(text: "これから", basis: .speech))
    }

    func testCancellingMidwayKeepsTheFinishedLinesAndARerunContinuesFromThere() async throws {
        let url = temporaryURL()
        try CandidatesFile.write((0..<4).map { line("文\($0)", start: Int64($0) * 5_000) }, to: url)
        let gate = FakeFusionModel(gateOpen: true) { FusionReply(text: $0.primary.text, basis: .speech) }
        let calls = Box(0)
        let counting = CountingModel(inner: gate, calls: calls, cancelAfter: 2)

        let task = Task { try await StageTwoFusion.run(candidatesURL: url, fusion: FusionService(model: { counting }), glossary: Glossary(), progress: { _ in }) }
        counting.attach(task)
        do {
            _ = try await task.value
            XCTFail("取り消されて投げる")
        } catch is CancellationError {}

        let done = try CandidatesFile.read(from: url).filter { $0.fused != nil }
        XCTAssertEqual(done.count, 2)

        let rerun = FakeFusionModel.echo()
        let outcomes = try await run(url, model: rerun)
        let rerunRequests = await rerun.requests
        XCTAssertEqual(rerunRequests.map(\.primary.text), ["文2", "文3"])
        XCTAssertEqual(outcomes.count, 4)
    }

    func testWithoutAModelEveryPendingLineIsKeptAsUnavailable() async throws {
        let url = temporaryURL()
        let id = UUID()
        try CandidatesFile.write([line("文", start: 0, id: id)], to: url)

        let outcomes = try await run(url, model: nil)

        XCTAssertEqual(outcomes[id], .kept(reason: .unavailable))
        XCTAssertEqual(try CandidatesFile.read(from: url).first?.fused, CandidateFusion(kept: "unavailable"))
    }

    func testUnavailableResultsAreFusedAgainWhenAModelIsAvailable() async throws {
        let url = temporaryURL()
        let unavailable = UUID(), failed = UUID()
        try CandidatesFile.write(
            [
                line("前回はmodelが無かった文", start: 0, id: unavailable, fused: CandidateFusion(kept: "unavailable")),
                line("前回は失敗した文", start: 5_000, id: failed, fused: CandidateFusion(kept: "failed", keptDetail: "x")),
            ], to: url)
        let model = FakeFusionModel.echo()

        let outcomes = try await run(url, model: model)

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["前回はmodelが無かった文"])
        XCTAssertEqual(outcomes[unavailable], .fused(text: "前回はmodelが無かった文", basis: .speech))
        XCTAssertEqual(outcomes[failed], .kept(reason: .failed("x")))
        XCTAssertEqual(
            try CandidatesFile.read(from: url).first { $0.utterance == unavailable }?.fused,
            CandidateFusion(text: "前回はmodelが無かった文", basis: "speech"))
    }

    func testUnavailableResultsAreLeftAloneWhileThereIsStillNoModel() async throws {
        let url = temporaryURL()
        let id = UUID()
        try CandidatesFile.write([line("文", start: 0, id: id, fused: CandidateFusion(kept: "unavailable"))], to: url)
        let before = try Data(contentsOf: url)

        let outcomes = try await run(url, model: nil)

        XCTAssertEqual(outcomes[id], .kept(reason: .unavailable))
        XCTAssertEqual(try Data(contentsOf: url), before, "ファイルへ何も追記しない")
    }

    func testSkipsEmptyAndOneCharacterCandidatesWithoutCallingTheModel() async throws {
        let url = temporaryURL()
        let id = UUID()
        try CandidatesFile.write([line("あ", start: 0, id: id)], to: url)
        let model = FakeFusionModel.echo()

        let outcomes = try await run(url, model: model)

        let requests = await model.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(outcomes[id], .kept(reason: .skipped))
    }

    func testRejectsAnOutputThatAddsContentTheCandidatesDoNotHave() async throws {
        let url = temporaryURL()
        let id = UUID()
        try CandidatesFile.write([line("今日は晴れです", start: 0, id: id)], to: url)
        let model = FakeFusionModel { _ in FusionReply(text: "明日の会議は全く別の内容で十時から始まります", basis: .mixed) }

        let outcomes = try await run(url, model: model)

        XCTAssertEqual(outcomes[id], .kept(reason: .rejected))
    }

    func testAModelErrorAndATimeoutKeepTheLineAndContinue() async throws {
        struct Boom: Error {}
        let url = temporaryURL()
        let ids = [UUID(), UUID()]
        try CandidatesFile.write([line("一つ目の文", start: 0, id: ids[0]), line("二つ目の文", start: 5_000, id: ids[1])], to: url)
        let model = FakeFusionModel(gateOpen: false) { _ in throw Boom() }

        // 門が閉じているので1件目はtimeoutになり、2件目も同じ
        let outcomes = try await run(url, model: model, timeout: .milliseconds(50))

        XCTAssertEqual(outcomes[ids[0]], .kept(reason: .failed("timeout")))
        XCTAssertEqual(outcomes[ids[1]], .kept(reason: .failed("timeout")))
        await model.openGate()
    }

    func testContextIsTheFusedSentencesOfThePrecedingUtterancesInTimeOrder() async throws {
        let url = temporaryURL()
        // 2つのsourceの行が混ざって並んでいても、文脈は発話の時系列順
        try CandidatesFile.write(
            [line("三番目の文", start: 20_000), line("一番目の文", start: 0), line("二番目の文", start: 10_000)], to: url)
        let model = FakeFusionModel { FusionReply(text: $0.primary.text + "。", basis: .speech) }

        _ = try await run(url, model: model)

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["一番目の文", "二番目の文", "三番目の文"])
        XCTAssertEqual(requests.map(\.context), [[], ["一番目の文。"], ["一番目の文。", "二番目の文。"]])
    }

    func testKeptFallbackSentencesReplaceTheKeptLinesInTheContextOfTheNextOnes() async throws {
        let url = temporaryURL()
        let first = UUID()
        try CandidatesFile.write(
            [line("一番目の一括認識", start: 0, id: first, fused: CandidateFusion(kept: "rejected")), line("二番目の文", start: 10_000)],
            to: url)
        let model = FakeFusionModel { FusionReply(text: $0.primary.text, basis: .speech) }

        _ = try await StageTwoFusion.run(
            candidatesURL: url, fusion: FusionService(model: { model }), glossary: Glossary(),
            keptFallbacks: [first: "一番目のライブ"], progress: { _ in })

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.context), [["一番目のライブ"]])
    }

    func testContextFollowsTheGivenCommonTimesInsteadOfEachSourcesAudioOffsets() async throws {
        let url = temporaryURL()
        let (mic, system) = (UUID(), UUID())
        // 音声先頭からのmsはmicが後（5秒）、systemが先（0秒）だが、共通の時刻ではmicが先
        try CandidatesFile.write(
            [line("systemの文", start: 0, id: system), line("micの文", start: 5_000, id: mic)], to: url)
        let model = FakeFusionModel { FusionReply(text: $0.primary.text + "。", basis: .speech) }

        _ = try await StageTwoFusion.run(
            candidatesURL: url, fusion: FusionService(model: { model }), glossary: Glossary(), startTimes: [mic: 1_000, system: 9_000],
            progress: { _ in })

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["micの文", "systemの文"])
        XCTAssertEqual(requests.last?.context, ["micの文。"])
    }

    func testContextIsCappedAtTheFivePrecedingUtterances() async throws {
        let url = temporaryURL()
        try CandidatesFile.write((0..<8).map { line("文その\($0)です", start: Int64($0) * 5_000) }, to: url)
        let model = FakeFusionModel.echo()

        _ = try await run(url, model: model)

        let requests = await model.requests
        XCTAssertEqual(requests.last?.context, (2..<7).map { "文その\($0)です" })
    }

    func testOnlyRestrictsWhichLinesAreFused() async throws {
        let url = temporaryURL()
        let keep = UUID(), stale = UUID()
        try CandidatesFile.write([line("現在の文", start: 0, id: keep), line("古い行の文", start: 5_000, id: stale)], to: url)
        let model = FakeFusionModel.echo()

        let outcomes = try await run(url, model: model, only: [keep])

        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["現在の文"])
        XCTAssertEqual(Array(outcomes.keys), [keep])
        XCTAssertNil(try CandidatesFile.read(from: url).first { $0.utterance == stale }?.fused)
    }

    func testProgressReachesOneAndIsCompleteForAFileWithNothingToDo() async throws {
        let url = temporaryURL()
        try CandidatesFile.write([line("文", start: 0, fused: CandidateFusion(kept: "skipped"))], to: url)
        let reported = Box([Double]())

        _ = try await StageTwoFusion.run(
            candidatesURL: url, fusion: FusionService(model: { FakeFusionModel.echo() }), glossary: Glossary(),
            progress: { fraction in reported.update { $0.append(fraction) } })

        XCTAssertEqual(reported.value, [1])
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
}

/// `cancelAfter`件目の応答を返した直後に、実行中のtaskを取り消す
private final class CountingModel: FusionModel, @unchecked Sendable {
    private let inner: FakeFusionModel
    private let calls: Box<Int>
    private let cancelAfter: Int
    private let task = Box<Task<[UUID: FusionOutcome], Error>?>(nil)

    init(inner: FakeFusionModel, calls: Box<Int>, cancelAfter: Int) {
        self.inner = inner
        self.calls = calls
        self.cancelAfter = cancelAfter
    }

    func attach(_ task: Task<[UUID: FusionOutcome], Error>) { self.task.update { $0 = task } }

    func fuse(_ request: FusionRequest) async throws -> FusionReply {
        let reply = try await inner.fuse(request)
        var count = 0
        calls.update { $0 += 1; count = $0 }
        if count == cancelAfter {
            while task.value == nil { await Task.yield() }
            task.value?.cancel()
        }
        return reply
    }
}
