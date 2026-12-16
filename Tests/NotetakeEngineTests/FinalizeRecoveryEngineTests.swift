import NotetakeCore
import XCTest

@testable import NotetakeEngine

private func makeItem(_ text: String, _ start: Int64, _ end: Int64, dictation: String) -> DualBatchRecognizer.Item {
    (
        TranscribedPhrase(runs: [TranscriptRun(text: text, startMS: start, endMS: end)], confidence: nil),
        [
            FusionCandidate(engine: .speech, text: text, startMS: start, endMS: end),
            FusionCandidate(engine: .dictation, text: dictation, startMS: start, endMS: end),
        ]
    )
}

private actor Spy {
    private(set) var speakerArguments: [Int?] = []
    private(set) var diarizeCalls = 0
    func diarize(_ speakers: Int?) { speakerArguments.append(speakers); diarizeCalls += 1 }
}

private func fakeEngines(spy: Spy = Spy(), failTranscribe: (any Error)? = nil) -> FinalizeEngines {
    FinalizeEngines(
        transcribe: { _, _ in
            if let failTranscribe { throw failTranscribe }
            return [makeItem("一つ目", 0, 1_000, dictation: "ひとつめ"), makeItem("二つ目", 1_000, 2_000, dictation: "ふたつめ")]
        },
        diarize: { _, speakers, _ in
            await spy.diarize(speakers)
            return OfflineSpeakerDiarization.Output(
                turns: [SpeakerTurn(speaker: "S1", startMS: 0, endMS: 1_000), SpeakerTurn(speaker: "S2", startMS: 1_000, endMS: 2_000)],
                centroids: ["S1": [1, 0], "S2": [0, 1]])
        })
}


/// iPhoneの収録後の確定（`StandaloneFinalizer`）。収録は本物の`LiveRecordingSession`で作り（偽の認識）、
/// 一段目の認識と話者分離は偽のengineで差し替える。Speechの使えないiOSシミュレーターでも走る
final class FinalizeRecoveryEngineTests: XCTestCase {
    private let owner = "私"
    private let input = InputDevice(name: "iPhoneのマイク", uid: "iphone-mic", spatial: false)
    private var root: URL!
    private var documents: URL { root.appendingPathComponent("Documents", isDirectory: true) }
    private var captureRoot: URL { root.appendingPathComponent("capture", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - 道具

    /// 2秒の収録（L1が2発話）を、本物のpipelineで作って閉じる。生音声・`session.json`・`timed.jsonl`・`final.md`が揃う
    @discardableResult
    private func record(prefix: String = "2026-12-11_153045-iphone") async throws -> String {
        let speech = ScriptedRecognizer()
        let clock = TestClock()
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: nil, inputFormat: ScriptedRecognizer.format, tickMS: 10, nowMS: { clock.now })
        let pipeline = try makeSingleLaneSession(
            prefix: prefix, outputDirectory: documents,
            captureDirectory: captureRoot.appendingPathComponent(prefix, isDirectory: true), owner: owner,
            input: input, transcriber: transcriber, fusion: FusionService(model: { nil }))
        try await pipeline.begin()
        for (index, text) in ["いち", "に"].enumerated() {
            await pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000 + Int64(index) * 1_000)
            await speech.emit(text, Int64(index) * 1_000, Int64(index + 1) * 1_000, final: true)
        }
        await pipeline.stop()
        await pipeline.settled()
        return prefix
    }

    private func finalizer(
        engines: @escaping @Sendable (CaptureSessionInfo, Glossary, @escaping @Sendable (String) -> Void) async throws -> FinalizeEngines,
        model: (any FusionModel)? = nil, now: @escaping @Sendable () -> Date = { Date() },
        glossary: @escaping @Sendable (String) -> Glossary = { GlossaryBuilder.assemble(base: Glossary(), owner: $0, pastSpeakerNames: []) },
        isRecordingOpen: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) -> StandaloneFinalizer {
        StandaloneFinalizer(
            configuration: .init(
                captureRoot: captureRoot, outputDirectory: documents, engines: engines, fusion: FusionService(model: { model }),
                glossary: glossary, now: now, isRecordingOpen: isRecordingOpen))
    }

    private func finalizer(
        _ engines: FinalizeEngines, model: (any FusionModel)? = nil, now: @escaping @Sendable () -> Date = { Date() }
    ) -> StandaloneFinalizer {
        finalizer(engines: { _, _, _ in engines }, model: model, now: now)
    }

    private func text(_ prefix: String, _ suffix: String) throws -> String {
        try String(contentsOf: documents.appendingPathComponent("\(prefix).\(suffix)"), encoding: .utf8)
    }

    private func records(_ prefix: String) throws -> [Record] {
        SessionTranscript.records(timedText: try text(prefix, "timed.jsonl"))
    }

    private func exists(_ prefix: String, _ suffix: String) -> Bool {
        FileManager.default.fileExists(atPath: documents.appendingPathComponent("\(prefix).\(suffix)").path)
    }

    private var noProgress: @Sendable (FinalizeUpdate) -> Void { { _ in } }

    // MARK: - 一段目

    func testAnUnfinalizedRecordingIsRecoveredFromItsRawAudioAndTheRawAudioIsKept() async throws {
        let prefix = try await record()
        XCTAssertTrue(try text(prefix, "final.md").contains("いち"), "停止時のfinal.mdはライブの文")
        let target = finalizer(fakeEngines())

        let before = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(before.actions, [.finalize(prefix: prefix)])

        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        let final = try text(prefix, "final.md")
        XCTAssertTrue(final.contains("一つ目") && final.contains("二つ目"), "L3の一段目がfinal.mdを上書きする")
        XCTAssertFalse(final.contains("いち"))
        XCTAssertTrue(final.contains("話者1") && final.contains("話者2"))
        let speakers = try await target.speakers(prefix: prefix)
        XCTAssertEqual(speakers?.run, 1)
        XCTAssertEqual(speakers?.speakers.count, 2)
        let candidates = try CandidatesFile.read(from: documents.appendingPathComponent("\(prefix).candidates.jsonl"))
        XCTAssertEqual(candidates.map(\.primary.text), ["一つ目", "二つ目"])
        XCTAssertEqual(candidates.first?.secondaries.map(\.text), ["ひとつめ"])
        XCTAssertTrue(StandaloneFinalizer.hasRawAudio(prefix: prefix, captureRoot: captureRoot), "一段目の後もすぐ消さない")
        XCTAssertTrue(exists(prefix, "candidates.jsonl"))

        // 二段目が残っているので、次の起動ではfuseになる
        let after = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(after.actions, [.fuse(prefix: prefix)])
    }

    func testAStaleFinalMarkdownIsRewrittenFromTheRecords() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines(), model: FakeFusionModel.echo())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        try await target.fuse(prefix: prefix, progress: noProgress)
        try FileManager.default.removeItem(at: documents.appendingPathComponent("\(prefix).final.md"))

        let recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [.render(prefix: prefix)])
        try await target.repair(prefix: prefix)

        XCTAssertTrue(try text(prefix, "final.md").contains("一つ目"))
    }

    func testARecordingThatIsStillBeingRecordedIsNotRecovered() async throws {
        let prefix = try await record()
        let recovery = await finalizer(fakeEngines()).recovery(recordingPrefix: prefix)
        XCTAssertEqual(recovery.actions, [])
    }

    func testAResultThatWasWrittenButNotImportedIsImportedWithoutRecognizingAgain() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        // 一段目が`finalize.json`まで書いて、取り込みの前に落ちた状態
        let output = try await FinalizeRunner.run(
            sessionDirectory: captureDirectory, run: 1, speakers: nil, engines: fakeEngines(), progress: { _, _, _ in })
        try CandidatesFile.write(output.candidates, to: SessionFiles.nextCandidatesURL(prefix: prefix, directory: documents))
        try JSONFile.write(output.result, to: CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory))
        let spy = Spy()
        let target = finalizer(fakeEngines(spy: spy, failTranscribe: CancellationError()))

        let recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [.importResult(prefix: prefix, run: 1)])
        try await target.finalize(prefix: prefix, speakers: nil, importOnly: true, progress: noProgress)

        XCTAssertTrue(try text(prefix, "final.md").contains("一つ目"))
        XCTAssertTrue(exists(prefix, "candidates.jsonl"), "候補は取り込みの前に置き換わる")
        XCTAssertFalse(exists(prefix, "candidates.next.jsonl"))
        let diarizeCalls = await spy.diarizeCalls
        XCTAssertEqual(diarizeCalls, 0, "取り込みだけで、認識も話者分離も行わない")
    }

    func testRefinalizingWithASpeakerCountPassesItToTheDiarizerAndStartsANewRun() async throws {
        let prefix = try await record()
        let spy = Spy()
        let target = finalizer(fakeEngines(spy: spy))
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        try await target.finalize(prefix: prefix, speakers: 3, manual: true, progress: noProgress)

        let arguments = await spy.speakerArguments
        XCTAssertEqual(arguments, [nil, 3])
        let speakers = try await target.speakers(prefix: prefix)
        XCTAssertEqual(speakers?.run, 2)
    }

    // MARK: - 縮退

    func testWithoutTheDiarizerModelEveryUtteranceIsTheOwnerAndTheReasonIsKept() async throws {
        let prefix = try await record()
        let spy = Spy()
        let target = finalizer(engines: { _, _, notice in
            try await fakeEngines(spy: spy).withoutDiarizerFallback(
                owner: "私", prepare: { throw URLError(.notConnectedToInternet) }, notice: notice)
        })

        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        let diarizeCalls = await spy.diarizeCalls
        XCTAssertEqual(diarizeCalls, 0, "modelを用意できなければ話者分離を呼ばない")
        let final = try text(prefix, "final.md")
        XCTAssertTrue(final.contains("一つ目") && final.contains("二つ目"))
        XCTAssertFalse(final.contains("話者1"))
        XCTAssertTrue(final.contains("私"))
        let notices = await target.notices(prefix: prefix)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("話者分離"))
        XCTAssertFalse(notices[0].contains("一つ目"), "通知に発話の本文を入れない")
        let speakers = try await target.speakers(prefix: prefix)
        XCTAssertEqual(speakers?.speakers.count, 0)
    }

    func testADiarizerFailureDuringTheRunFallsBackButCancellationDoesNot() async throws {
        let failing = FinalizeEngines(
            transcribe: { _, _ in [makeItem("一つ目", 0, 1_000, dictation: "ひとつめ")] },
            diarize: { _, _, _ in throw URLError(.cannotConnectToHost) })
        let notices = NoticeLog()
        let fallback = try await failing.withoutDiarizerFallback(owner: "私", prepare: {}, notice: { notices.add($0) })
        let output = try await fallback.diarize(try MappedPCMSampleSource(url: try silence()), nil) { _ in }
        XCTAssertEqual(output.turns, [])
        XCTAssertEqual(notices.all.count, 1)

        let cancelled = FinalizeEngines(
            transcribe: { _, _ in [] }, diarize: { _, _, _ in throw CancellationError() })
        let kept = try await cancelled.withoutDiarizerFallback(owner: "私", prepare: {}, notice: { notices.add($0) })
        do {
            _ = try await kept.diarize(try MappedPCMSampleSource(url: try silence()), nil) { _ in }
            XCTFail("取り消しは縮退せず投げる")
        } catch is CancellationError {}
        XCTAssertEqual(notices.all.count, 1)
    }

    private final class NoticeLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ value: String) { lock.withLock { items.append(value) } }
        var all: [String] { lock.withLock { items } }
    }

    private func silence() throws -> URL {
        let url = root.appendingPathComponent("silence-\(UUID().uuidString).pcm")
        try CapturePCM.encode([Float](repeating: 0, count: 16_000)).write(to: url)
        return url
    }

    // MARK: - 失敗

    func testRepeatedAutomaticFailuresGiveUpButManualAndCancelledRunsAreNotCounted() async throws {
        let prefix = try await record()
        let failing = finalizer(fakeEngines(failTranscribe: URLError(.badServerResponse)))

        for _ in 0..<2 {
            do {
                try await failing.finalize(prefix: prefix, speakers: nil, progress: noProgress)
                XCTFail("失敗するはず")
            } catch is URLError {}
        }
        do { try await failing.finalize(prefix: prefix, speakers: nil, manual: true, progress: noProgress) } catch {}
        let cancelling = finalizer(fakeEngines(failTranscribe: CancellationError()))
        do { try await cancelling.finalize(prefix: prefix, speakers: nil, progress: noProgress) } catch {}

        var recovery = await failing.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [.finalize(prefix: prefix)], "2回の失敗では諦めない")

        for _ in 0..<2 { do { try await failing.finalize(prefix: prefix, speakers: nil, progress: noProgress) } catch {} }
        recovery = await failing.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [])
        XCTAssertEqual(recovery.gaveUp, [prefix])
    }

    /// 取り消されるまで待ち、取り消しを`CancellationError`ではなく自分のerror型で返す偽のengine
    /// （SpeechAnalyzerやCoreMLが、取り消しを自分のerrorで返す振る舞い）
    private func cancelledInItsOwnWay(_ stall: Stall) -> FinalizeEngines {
        FinalizeEngines(
            transcribe: { _, _ in
                await stall.enter()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    throw URLError(.cancelled)
                }
                return []
            },
            diarize: { _, _, _ in OfflineSpeakerDiarization.Output(turns: [], centroids: [:]) })
    }

    func testAnErrorThrownInACancelledContextIsACancellationNotAFailure() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let stall = Stall()
        let target = finalizer(cancelledInItsOwnWay(stall))
        let task = Task { try await target.finalize(prefix: prefix, speakers: nil, progress: { _ in }) }
        await stall.waitEntered()

        task.cancel()
        let result = await task.result

        guard case .failure(let error) = result else { return XCTFail("取り消された確定は成功にならない") }
        XCTAssertTrue(error is CancellationError, "別の型のerrorでも、取り消しとして伝える: \(error)")
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 0, "取り消しは失敗に数えない")
    }

    func testADiarizerErrorThrownInACancelledContextDoesNotDegrade() async throws {
        let notices = NoticeLog()
        let stall = Stall()
        let engines = FinalizeEngines(
            transcribe: { _, _ in [] },
            diarize: { _, _, _ in
                await stall.enter()
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    throw URLError(.cancelled)
                }
                return OfflineSpeakerDiarization.Output(turns: [], centroids: [:])
            })
        let kept = try await engines.withoutDiarizerFallback(owner: "私", prepare: {}, notice: { notices.add($0) })
        let source = try MappedPCMSampleSource(url: try silence())
        let task = Task { try await kept.diarize(source, nil) { _ in } }
        await stall.waitEntered()

        task.cancel()
        let result = await task.result

        if case .success = result { XCTFail("取り消された話者分離は、全員ownerの結果として成功にならない") }
        XCTAssertEqual(notices.all, [], "縮退の通知を出さない")
    }

    // MARK: - 開いている収録

    func testAStillOpenRecordingIsNeitherFinalizedNorFusedAndDoesNotCountAnAttempt() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let spy = Spy()
        let target = finalizer(
            engines: { _, _, _ in fakeEngines(spy: spy) }, model: FakeFusionModel.echo(), isRecordingOpen: { $0 == prefix })
        let before = try text(prefix, "timed.jsonl")

        for importOnly in [false, true] {
            do {
                try await target.finalize(prefix: prefix, speakers: nil, importOnly: importOnly, progress: noProgress)
                XCTFail("開いている収録は確定しない")
            } catch let error as StandaloneFinalizerError {
                XCTAssertEqual(error, .recordingOpen(prefix))
            }
        }
        do {
            try await target.fuse(prefix: prefix, progress: noProgress)
            XCTFail("開いている収録は合成しない")
        } catch let error as StandaloneFinalizerError {
            XCTAssertEqual(error, .recordingOpen(prefix))
        }

        XCTAssertEqual(try text(prefix, "timed.jsonl"), before, "ライブの書き手が書き続けるtimed.jsonlに触れない")
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 0)
        let diarizeCalls = await spy.diarizeCalls
        XCTAssertEqual(diarizeCalls, 0)
    }

    func testARecordingThatClosedAfterTheScanIsFinalizedNormally() async throws {
        let prefix = try await record()
        let open = OpenFlag(true)
        let target = finalizer(engines: { _, _, _ in fakeEngines() }, isRecordingOpen: { _ in open.value })

        do {
            try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
            XCTFail("開いている間は見送る")
        } catch is StandaloneFinalizerError {}
        open.value = false
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        XCTAssertTrue(try text(prefix, "final.md").contains("一つ目"), "閉じた後は通常どおり確定する")
    }

    private final class OpenFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    // MARK: - 落ちた時の数え上げ（jetsam）

    /// 認識が始まったら知らせ、取り消されるまで返らない偽のengine（processごと落ちた状態の代わり）
    private actor Stall {
        private var entered = false
        func enter() { entered = true }
        func waitEntered() async {
            for _ in 0..<500 {
                if entered { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    private func stallingEngines(_ stall: Stall) -> FinalizeEngines {
        FinalizeEngines(
            transcribe: { _, _ in
                await stall.enter()
                try await Task.sleep(for: .seconds(60))
                return []
            },
            diarize: { _, _, _ in OfflineSpeakerDiarization.Output(turns: [], centroids: [:]) })
    }

    func testTheAttemptIsCountedBeforeRecognitionStartsSoACrashInTheMiddleIsCounted() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        try FinalizeAttempts.write(3, sessionDirectory: captureDirectory)  // 前の3回は落ちた
        let stall = Stall()
        let target = finalizer(stallingEngines(stall))
        let before = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(before.actions, [.finalize(prefix: prefix)], "3回の失敗までは再試行する")

        let task = Task { try await target.finalize(prefix: prefix, speakers: nil, progress: { _ in }) }
        await stall.waitEntered()

        // ここでprocessが落ちたとすると、終了処理は走らない。開始の前に数えてあるので、次の起動は諦める
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 4)
        let afterCrash = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(afterCrash.actions, [])
        XCTAssertEqual(afterCrash.gaveUp, [prefix], "外したことを画面へ出すため、諦めた収録として返す")

        task.cancel()
        _ = await task.result
    }

    func testCancellationAndManualFailureGiveTheAttemptBackAndSuccessClearsIt() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        try FinalizeAttempts.write(1, sessionDirectory: captureDirectory)

        let stall = Stall()
        let cancelled = finalizer(stallingEngines(stall))
        let task = Task { try await cancelled.finalize(prefix: prefix, speakers: nil, progress: { _ in }) }
        await stall.waitEntered()
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 2)
        task.cancel()
        _ = await task.result
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 1, "取り消しは失敗に数えない")

        let failing = finalizer(fakeEngines(failTranscribe: URLError(.badServerResponse)))
        do { try await failing.finalize(prefix: prefix, speakers: nil, manual: true, progress: noProgress) } catch {}
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 1, "手動の失敗は数えない")
        do { try await failing.finalize(prefix: prefix, speakers: nil, progress: noProgress) } catch {}
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 2, "自動の失敗は数える")

        try await finalizer(fakeEngines()).finalize(prefix: prefix, speakers: nil, progress: noProgress)
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 0)
    }

    // MARK: - 確定し直しの途中で落ちた時

    func testARefinalizeThatWasInterruptedResumesAndIsNotPrunedUntilItEnds() async throws {
        let prefix = try await record()
        let base = Date()
        let first = finalizer(fakeEngines(), now: { base })
        try await first.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        try await first.requestRefinalize(prefix: prefix, speakers: 3)
        // 依頼の後、確定し直しの途中で落ちた。確定済みなので、印が無ければ`.finalize`は出ない
        let recovery = await first.recovery(recordingPrefix: nil)
        XCTAssertFalse(recovery.actions.contains(.finalize(prefix: prefix)))
        XCTAssertEqual(recovery.refinalizations, [.init(prefix: prefix, speakers: 3)])

        let old = finalizer(fakeEngines(), now: { base.addingTimeInterval(30 * 86_400) })
        let pruned = await old.pruneRawAudio()
        XCTAssertEqual(pruned, [], "確定し直しの依頼が残る生音声は、7日を過ぎても消さない")
        XCTAssertTrue(StandaloneFinalizer.hasRawAudio(prefix: prefix, captureRoot: captureRoot))

        let spy = Spy()
        let resumed = finalizer(fakeEngines(spy: spy))
        try await resumed.finalize(prefix: prefix, speakers: 3, manual: true, progress: noProgress)
        let arguments = await spy.speakerArguments
        XCTAssertEqual(arguments, [3])
        let after = await resumed.recovery(recordingPrefix: nil)
        XCTAssertEqual(after.refinalizations, [], "成功したら印を消す")
        let prunedAfter = await old.pruneRawAudio()
        XCTAssertEqual(prunedAfter, [prefix], "印が消えれば、7日の削除に当たる")
    }

    func testTheRefinalizeRequestIsRemovedWhenTheUserCancelsOrAManualRunFailsButKeptWhenInterrupted() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        try await target.requestRefinalize(prefix: prefix, speakers: 2)
        await target.cancelRefinalize(prefix: prefix)
        var recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.refinalizations, [], "利用者が取り消したら印を消す")

        try await target.requestRefinalize(prefix: prefix, speakers: 2)
        let stall = Stall()
        let stalling = finalizer(stallingEngines(stall))
        let task = Task { try await stalling.finalize(prefix: prefix, speakers: 2, manual: true, progress: { _ in }) }
        await stall.waitEntered()
        task.cancel()
        _ = await task.result
        recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.refinalizations.map(\.prefix), [prefix], "打ち切りでは依頼を残して続きから行う")

        let failing = finalizer(fakeEngines(failTranscribe: URLError(.badServerResponse)))
        do { try await failing.finalize(prefix: prefix, speakers: 2, manual: true, progress: noProgress) } catch {}
        recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.refinalizations, [], "失敗は利用者に伝わるので、自動では繰り返さない")
    }

    func testARefinalizeThatKeepsCrashingIsGivenUpAndReported() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        try await target.requestRefinalize(prefix: prefix, speakers: 2)
        try FinalizeAttempts.write(4, sessionDirectory: captureRoot.appendingPathComponent(prefix))

        let recovery = await target.recovery(recordingPrefix: nil)

        XCTAssertEqual(recovery.refinalizations, [])
        XCTAssertEqual(recovery.gaveUp, [prefix])
        let again = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(again.gaveUp, [], "依頼を外したので、次の回復では繰り返さない")
    }

    func testTheIPhoneRecordingKeepsItsPlatformThroughFinalizeSoTheLocationLabelSaysIPhone() async throws {
        let prefix = try await record()
        let info = try JSONDecoder().decode(
            CaptureSessionInfo.self,
            from: Data(contentsOf: CaptureSessionPaths.sessionInfoURL(sessionDirectory: captureRoot.appendingPathComponent(prefix))))
        XCTAssertEqual(info.platform, .ios)

        try await finalizer(fakeEngines()).finalize(prefix: prefix, speakers: nil, progress: noProgress)

        let markdown = try String(contentsOf: documents.appendingPathComponent("\(prefix).final.md"), encoding: .utf8)
        XCTAssertTrue(markdown.contains("（iPhone）"), "Macと出さない")
        XCTAssertFalse(markdown.contains("（Mac"))
    }

    func testAManualRefinalizeRequestResetsTheAttemptsLeftOverByRecovery() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let target = finalizer(fakeEngines(failTranscribe: URLError(.badServerResponse)))
        try FinalizeAttempts.write(4, sessionDirectory: captureDirectory)  // 回復が上限を超えて印を外した後

        try await target.requestRefinalize(prefix: prefix, speakers: nil)

        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 0)
        // 手動の失敗は数えない。戻していなければ、次の自動の失敗が上限（4）を越えて即gaveUpになる
        do { try await target.finalize(prefix: prefix, speakers: nil, manual: true, progress: noProgress) } catch {}
        do { try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress) } catch {}
        let recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.gaveUp, [], "1回の失敗で諦めない")
    }

    // MARK: - 整形とgate

    #if canImport(FoundationModels)
    private final class ChunkLog: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    func testPolishingWaitsForLiveFusionThroughTheGateAndRunsWithoutOne() async throws {
        let prefix = try await record()
        let timedURL = documents.appendingPathComponent("\(prefix).timed.jsonl")
        let outputURL = documents.appendingPathComponent("\(prefix).polished.md")
        let chunks = ChunkLog()
        let polishChunk: @Sendable (PolishChunk, Int) async -> [(speaker: String, text: String)]? = { chunk, _ in
            chunks.add()
            return chunk.body.map { (speaker: $0.speaker, text: $0.text) }
        }

        // 合成の入口を渡さなければ、待たずに終わる（Macの`notetaked polish`と同じ）
        _ = try await Polisher.polishFile(
            timedURL: timedURL, outputURL: outputURL, maxCharacters: 4_000, timeZone: .current, fusion: nil,
            polishChunk: polishChunk, progress: { _, _ in }, log: { _ in })
        XCTAssertGreaterThan(chunks.value, 0)
        let withoutGate = chunks.value

        // ライブの要求を1件、modelの中で止めておく（待ち行列が空にならない間、整形は進めない）
        let live = FakeFusionModel.echo(gateOpen: false)
        let fusion = FusionService(model: { live })
        await fusion.submit(
            id: UUID(), request: FusionRequest(primary: FusionCandidate(engine: .speech, text: "ライブ", startMS: 0, endMS: 1_000)),
            priority: .mic, deliver: { _ in })
        await live.waitForCalls(1)
        let task = Task {
            try await Polisher.polishFile(
                timedURL: timedURL, outputURL: outputURL, maxCharacters: 4_000, timeZone: .current, fusion: fusion,
                polishChunk: polishChunk, progress: { _, _ in }, log: { _ in })
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(chunks.value, withoutGate, "ライブの合成が待っている間は、整形のchunkを進めない")

        await live.openGate()
        _ = try await task.value
        XCTAssertEqual(chunks.value, withoutGate * 2)
    }

    func testAChunkThatDoesNotRespondTimesOutAndKeepsTheOriginalTextWhileTheGateIsReleased() async throws {
        let prefix = try await record()
        let timedURL = documents.appendingPathComponent("\(prefix).timed.jsonl")
        let outputURL = documents.appendingPathComponent("\(prefix).polished.md")
        let logs = NoticeLog()
        let fusion = FusionService(model: { nil })

        _ = try await Polisher.polishFile(
            timedURL: timedURL, outputURL: outputURL, maxCharacters: 4_000, timeZone: .current, fusion: fusion,
            chunkTimeout: .milliseconds(100),
            polishChunk: { _, _ in
                try? await Task.sleep(for: .seconds(60))
                return [(speaker: "私", text: "整形したはずの文")]
            }, progress: { _, _ in }, log: { logs.add($0) })

        let polished = try String(contentsOf: outputURL, encoding: .utf8)
        XCTAssertTrue(polished.contains("いち"), "時間切れのchunkは整形前の文のまま残る")
        XCTAssertFalse(polished.contains("整形したはずの文"))
        XCTAssertTrue(logs.all.contains { $0.contains("timed out") })
        // gateを握ったままにしない: ライブの合成が空いたgateをすぐ使える
        let granted = try await fusion.runStageTwo { true }
        XCTAssertTrue(granted)
    }
    #endif

    // MARK: - 二段目

    func testStageTwoContinuesFromTheCandidatesWithoutFusingFinishedLinesAgain() async throws {
        let prefix = try await record()
        let model = FakeFusionModel { FusionReply(text: $0.secondaries.first?.text ?? $0.primary.text, basis: .dictation) }
        let target = finalizer(fakeEngines(), model: model)
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        // 1行目の合成の結果だけを`candidates.jsonl`へ書いて落ちた状態
        let candidatesURL = documents.appendingPathComponent("\(prefix).candidates.jsonl")
        var first = try XCTUnwrap(try CandidatesFile.read(from: candidatesURL).first)
        first.fused = CandidateFusion(text: "ひとつめ", basis: "dictation")
        try CandidatesFile.append(first, to: candidatesURL)
        let recovery = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [.fuse(prefix: prefix)])

        let revised = try await target.fuse(prefix: prefix, progress: noProgress)

        XCTAssertEqual(revised, 2)
        let requests = await model.requests
        XCTAssertEqual(requests.map(\.primary.text), ["二つ目"], "結果のある行はmodelを呼ばない")
        let final = try text(prefix, "final.md")
        XCTAssertTrue(final.contains("ひとつめ") && final.contains("ふたつめ"))
        let revisions = try records(prefix).compactMap { if case .revision(let r) = $0, r.layer == .L3 { r } else { nil } }
        XCTAssertEqual(revisions.count, 2)
        let after = await target.recovery(recordingPrefix: nil)
        XCTAssertEqual(after.actions, [])
        let again = try await target.fuse(prefix: prefix, progress: noProgress)
        XCTAssertEqual(again, 0)
    }

    func testStageTwoReportsProgressAndGivesTheModelTheOwnerAndPastSpeakerNamesAsGlossary() async throws {
        let prefix = try await record()
        // 過去の収録で付けた名前は、Documentsの`*.speakers.json`から引く
        let past = SpeakersFile(
            run: 1, speakers: [.init(id: "s1", source: .mic, name: "山田", speechSeconds: 3, excerpt: "", firstStartMS: 0, centroid: [])])
        try past.write(to: SpeakersFile.url(prefix: "2026-12-01_100000", directory: documents))
        let model = FakeFusionModel.echo()
        let documents = self.documents
        let target = finalizer(
            engines: { _, _, _ in fakeEngines() }, model: model,
            glossary: { owner in
                GlossaryBuilder.assemble(
                    base: Glossary(terms: ["Notetake"]), owner: owner,
                    pastSpeakerNames: GlossaryBuilder.pastSpeakerNames(in: documents))
            })
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        let fractions = FractionLog()

        try await target.fuse(prefix: prefix) { fractions.add($0) }

        let requests = await model.requests
        XCTAssertTrue(requests.allSatisfy { $0.glossary.contains("私") && $0.glossary.contains("山田") && $0.glossary.contains("Notetake") })
        XCTAssertEqual(fractions.all.first?.stage, .fusion)
        XCTAssertEqual(fractions.all.last?.fraction, 1)
    }

    private final class FractionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [FinalizeUpdate] = []
        func add(_ value: FinalizeUpdate) { lock.withLock { items.append(value) } }
        var all: [FinalizeUpdate] { lock.withLock { items } }
    }

    func testWithoutAModelStageTwoKeepsTheFirstStageSentencesAndRetriesWhenAModelAppears() async throws {
        let prefix = try await record()
        let noModel = finalizer(fakeEngines())
        try await noModel.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        _ = try await noModel.fuse(prefix: prefix, progress: noProgress)
        XCTAssertTrue(try text(prefix, "final.md").contains("一つ目"))
        let stable = await noModel.recovery(recordingPrefix: nil)
        XCTAssertEqual(stable.actions, [], "modelが無いままなら、回復のたびに仕事を積み直さない")

        let model = FakeFusionModel { FusionReply(text: $0.secondaries.first?.text ?? $0.primary.text, basis: .dictation) }
        let withModel = finalizer(fakeEngines(), model: model)
        let recovery = await withModel.recovery(recordingPrefix: nil)
        XCTAssertEqual(recovery.actions, [.fuse(prefix: prefix)])
        _ = try await withModel.fuse(prefix: prefix, progress: noProgress)
        XCTAssertTrue(try text(prefix, "final.md").contains("ひとつめ"))
    }

    // MARK: - 生音声の保持

    func testRawAudioIsPrunedOnlyAfterSevenDaysAndOnlyForFinalizedRecordings() async throws {
        let finalizedPrefix = try await record(prefix: "2026-12-11_100000-iphone")
        let unfinalizedPrefix = try await record(prefix: "2026-12-11_110000-iphone")
        let base = Date()
        let target = finalizer(fakeEngines(), now: { base })
        try await target.finalize(prefix: finalizedPrefix, speakers: nil, progress: noProgress)

        let sixDays = finalizer(fakeEngines(), now: { base.addingTimeInterval(6 * 86_400) })
        let early = await sixDays.pruneRawAudio()
        XCTAssertEqual(early, [])
        XCTAssertTrue(StandaloneFinalizer.hasRawAudio(prefix: finalizedPrefix, captureRoot: captureRoot))

        let eightDays = finalizer(fakeEngines(), now: { base.addingTimeInterval(8 * 86_400) })
        let pruned = await eightDays.pruneRawAudio()

        XCTAssertEqual(pruned, [finalizedPrefix], "一段目が済んで7日を過ぎた生音声だけを消す")
        XCTAssertFalse(StandaloneFinalizer.hasRawAudio(prefix: finalizedPrefix, captureRoot: captureRoot))
        XCTAssertTrue(StandaloneFinalizer.hasRawAudio(prefix: unfinalizedPrefix, captureRoot: captureRoot), "確定していない生音声は消さない")
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: CaptureSessionPaths.sessionInfoURL(sessionDirectory: captureRoot.appendingPathComponent(finalizedPrefix)).path),
            "二段目が辿るsession.jsonは残す")
        // 消した後も、二段目の続きは回復できる。確定し直しの入口は、生音声が無いので出さない
        let recovery = await eightDays.recovery(recordingPrefix: nil)
        XCTAssertTrue(recovery.actions.contains(.fuse(prefix: finalizedPrefix)))
        XCTAssertFalse(recovery.actions.contains(.finalize(prefix: finalizedPrefix)))
    }

    func testARecordingWithAnImportPendingIsNotPrunedEvenWhenOld() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let output = try await FinalizeRunner.run(
            sessionDirectory: captureDirectory, run: 1, speakers: nil, engines: fakeEngines(), progress: { _, _, _ in })
        try JSONFile.write(output.result, to: CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory))
        let target = finalizer(fakeEngines(), now: { Date().addingTimeInterval(30 * 86_400) })

        let pruned = await target.pruneRawAudio()

        XCTAssertEqual(pruned, [], "取り込みの済んでいない結果がある間は、生音声を消さない")
    }

    // MARK: - MacとiPhoneが共有する部品（一段目の取り込み・二段目）

    private func sessionInfo(_ prefix: String) throws -> CaptureSessionInfo {
        var info = try XCTUnwrap(
            try JSONFile.read(
                CaptureSessionInfo.self,
                from: CaptureSessionPaths.sessionInfoURL(sessionDirectory: captureRoot.appendingPathComponent(prefix))))
        info.outputDirectory = documents.path
        return info
    }

    /// 一段目が`finalize.json`と`candidates.next.jsonl`まで書いた状態にする
    private func writeFirstStageResult(prefix: String, run: Int) async throws {
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let output = try await FinalizeRunner.run(
            sessionDirectory: captureDirectory, run: run, speakers: nil, engines: fakeEngines(), progress: { _, _, _ in })
        try CandidatesFile.write(output.candidates, to: SessionFiles.nextCandidatesURL(prefix: prefix, directory: documents))
        try JSONFile.write(output.result, to: CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory))
    }

    func testFirstStageCommitPromotesTheCandidatesImportsTheResultAndClearsTheAttemptCount() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        try await writeFirstStageResult(prefix: prefix, run: 1)
        try FinalizeAttempts.write(2, sessionDirectory: captureDirectory)

        let outcome = try await FirstStageCommit.commit(
            prefix: prefix, expectedRun: 1, info: try sessionInfo(prefix), sessionDirectory: captureDirectory,
            archive: SessionArchive(), receivedAt: 1_000)

        XCTAssertEqual(outcome.event.run, 1)
        XCTAssertTrue(try text(prefix, "final.md").contains("一つ目"))
        XCTAssertTrue(exists(prefix, "candidates.jsonl"))
        XCTAssertFalse(exists(prefix, "candidates.next.jsonl"), "取り込みの前に候補が置き換わっている")
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 0)
    }

    func testFirstStageCommitRefusesAResultOfAnotherRunAndLeavesTheCandidatesAndTheCountAlone() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        try await writeFirstStageResult(prefix: prefix, run: 1)
        try FinalizeAttempts.write(2, sessionDirectory: captureDirectory)

        do {
            _ = try await FirstStageCommit.commit(
                prefix: prefix, expectedRun: 2, info: try sessionInfo(prefix), sessionDirectory: captureDirectory,
                archive: SessionArchive(), receivedAt: 1_000)
            XCTFail("回が合わない結果は取り込まない")
        } catch let error as StandaloneFinalizerError {
            XCTAssertEqual(error, .resultMismatch(expected: 2, actual: 1))
        }

        XCTAssertTrue(exists(prefix, "candidates.next.jsonl"))
        XCTAssertEqual(try FinalizeAttempts.read(sessionDirectory: captureDirectory), 2)
    }

    func testFirstStageRunIsTheNextRunAfterTheFinalizedOnesAndImportOnlyTakesTheRunOfTheResult() async throws {
        let prefix = try await record()
        let captureDirectory = captureRoot.appendingPathComponent(prefix)
        let resultURL = CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory)
        let info = try sessionInfo(prefix)

        XCTAssertEqual(
            try FirstStageCommit.run(
                importOnly: false, prefix: prefix, records: [], device: info.device, resultURL: resultURL), 1)
        XCTAssertThrowsError(
            try FirstStageCommit.run(
                importOnly: true, prefix: prefix, records: [], device: info.device, resultURL: resultURL)
        ) { XCTAssertEqual($0 as? StandaloneFinalizerError, .resultMissing(prefix), "結果が無い取り込みだけは、結果が無いと伝える") }

        try await writeFirstStageResult(prefix: prefix, run: 3)
        XCTAssertEqual(
            try FirstStageCommit.run(
                importOnly: true, prefix: prefix, records: [], device: info.device, resultURL: resultURL), 3)
    }

    func testStageTwoRunnerFusesTheRemainingLinesAndReportsTheRunAndTheRevisionCount() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        let started = RunLog()

        let report = try await StageTwoRunner.run(
            prefix: prefix, info: try sessionInfo(prefix), archive: SessionArchive(),
            fusion: FusionService(model: { FakeFusionModel.echo() }), glossary: { Glossary() }, timeout: .seconds(10),
            started: { started.add($0) }, progress: { _ in })

        XCTAssertEqual(report, StageTwoRunner.Report(revisionCount: 2, run: 1))
        XCTAssertEqual(started.all, [1])
    }

    func testStageTwoRunnerKeepsTheBatchSentenceWhenTheFusionIsKept() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        // 候補に無い内容を足す出力は作りすぎ検査で不採用になる
        let model = FakeFusionModel { _ in FusionReply(text: "候補のどこにも無い全く別の長い文章です", basis: .mixed) }

        let report = try await StageTwoRunner.run(
            prefix: prefix, info: try sessionInfo(prefix), archive: SessionArchive(),
            fusion: FusionService(model: { model }), glossary: { Glossary() }, timeout: .seconds(10),
            started: { _ in }, progress: { _ in })

        XCTAssertEqual(report?.revisionCount, 2)
        let revisions = try records(prefix).compactMap { record -> RevisionRecord? in
            if case .revision(let revision) = record, revision.layer == .L3 { return revision }
            return nil
        }
        XCTAssertEqual(revisions.map(\.kept), ["rejected", "rejected"])
        XCTAssertEqual(revisions.map(\.text), [nil, nil], "不採用の改訂は文を持たない")
        XCTAssertEqual(revisions.map(\.keptDetail), [nil, nil])
        let final = try text(prefix, "final.md")
        XCTAssertTrue(final.contains("一つ目") && final.contains("二つ目"), "一括認識の文のまま")
        XCTAssertFalse(final.contains("いち"), "ライブの文へは倒さない")
    }

    func testStageTwoRunnerDoesNothingAndCallsNoCallbackWhenNoLineRemains() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines(), model: FakeFusionModel.echo())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)
        try await target.fuse(prefix: prefix, progress: noProgress)
        let started = RunLog()
        let glossaryCalls = RunLog()

        let report = try await StageTwoRunner.run(
            prefix: prefix, info: try sessionInfo(prefix), archive: SessionArchive(),
            fusion: FusionService(model: { FakeFusionModel.echo() }),
            glossary: { glossaryCalls.add(0); return Glossary() }, timeout: .seconds(10),
            started: { started.add($0) }, progress: { _ in })

        XCTAssertNil(report)
        XCTAssertTrue(started.all.isEmpty && glossaryCalls.all.isEmpty, "仕事が無い収録では用語集も読まない")
    }

    private final class RunLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Int?] = []
        func add(_ value: Int?) { lock.withLock { items.append(value) } }
        var all: [Int?] { lock.withLock { items } }
    }

    // MARK: - 話者の名前付け

    func testRenamingASpeakerRewritesTheSpeakersFileAndTheFinalMarkdown() async throws {
        let prefix = try await record()
        let target = finalizer(fakeEngines())
        try await target.finalize(prefix: prefix, speakers: nil, progress: noProgress)

        try await target.renameSpeaker(prefix: prefix, id: "s1", name: "田中")

        let speakers = try await target.speakers(prefix: prefix)
        XCTAssertEqual(speakers?.speakers.first { $0.id == "s1" }?.name, "田中")
        XCTAssertTrue(try text(prefix, "final.md").contains("田中"))
    }
}
