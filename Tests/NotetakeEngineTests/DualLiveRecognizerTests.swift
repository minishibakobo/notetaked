import AVFoundation
import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 固定の結果を流す偽の認識。Speechが動かないiOSシミュレーターでも`DualLiveRecognizer`の振り分けを試せる
actor ScriptedRecognizer: LiveRecognizer {
    nonisolated let inputFormat: AVAudioFormat
    private var continuation: AsyncStream<TranscriptPiece>.Continuation?
    private(set) var fedFrames = 0
    private(set) var cancelled = false
    private(set) var finished = false
    var finishError: Error?
    var startError: Error?
    var finishDelay: Duration?
    /// `finish()`が結果のstreamを閉じる前に流す最後の確定（本物の認識器が、finishで残りを確定するのと同じ）
    var lastFinal: (text: String, startMS: Int64, endMS: Int64)?

    init(format: AVAudioFormat = ScriptedRecognizer.format) {
        inputFormat = format
    }

    static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func start() async throws -> AsyncStream<TranscriptPiece> {
        if let startError { throw startError }
        let (stream, continuation) = AsyncStream<TranscriptPiece>.makeStream()
        self.continuation = continuation
        return stream
    }

    func emit(_ text: String, _ start: Int64, _ end: Int64, final: Bool, runs: [TranscriptRun] = []) {
        continuation?.yield(
            TranscriptPiece(text: text, startMS: start, endMS: end, confidence: nil, isFinal: final, runs: runs))
    }

    func feed(_ buffer: sending AVAudioPCMBuffer, at sampleTime: AVAudioFramePosition) {
        fedFrames += Int(buffer.frameLength)
    }

    func finish() async throws {
        if let finishDelay { try await Task.sleep(for: finishDelay) }
        finished = true
        if let lastFinal { emit(lastFinal.text, lastFinal.startMS, lastFinal.endMS, final: true) }
        continuation?.finish()
        if let finishError { throw finishError }
    }

    func cancel() async {
        cancelled = true
        continuation?.finish()
    }

    func setFinishError(_ error: Error) { finishError = error }
    func setStartError(_ error: Error) { startError = error }
    func setFinishDelay(_ delay: Duration) { finishDelay = delay }
    func setLastFinal(_ text: String, _ start: Int64, _ end: Int64) { lastFinal = (text, start, end) }

    /// finish / cancelの前に結果のstreamだけが終わる（認識が途中で死ぬ）
    func endStream() { continuation?.finish() }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms: Int64 = 0

    var now: Int64 { lock.withLock { ms } }
    func advance(toMS value: Int64) { lock.withLock { ms = value } }
}

/// 出力のstreamを別Taskで集める
actor OutputCollector {
    private(set) var outputs: [LiveLayerOutput] = []
    private(set) var ended = false

    func run(_ stream: AsyncStream<LiveLayerOutput>) async {
        for await output in stream { outputs.append(output) }
        ended = true
    }

    func waitUntil(timeout: TimeInterval = 5, _ predicate: @Sendable ([LiveLayerOutput]) -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate(outputs) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return predicate(outputs)
    }

    func waitUntilEnded(timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !ended { try? await Task.sleep(for: .milliseconds(5)) }
        return ended
    }

    var volatileTexts: [String] { outputs.compactMap { if case .volatile(let t) = $0 { t } else { nil } } }
    var primaryCount: Int { outputs.filter { if case .primary = $0 { true } else { false } }.count }
    var errors: [String] { outputs.compactMap { if case .error(let t) = $0 { t } else { nil } } }
    var logs: [String] { outputs.compactMap { if case .log(let t) = $0 { t } else { nil } } }
    var readies: [(primary: FusionCandidate, secondaries: [FusionCandidate])] {
        outputs.compactMap {
            if case .candidatesReady(_, let primary, let secondaries) = $0 { (primary, secondaries) } else { nil }
        }
    }
}

final class DualLiveRecognizerTests: XCTestCase {
    private struct Rig {
        let transcriber: DualLiveRecognizer
        let speech: ScriptedRecognizer
        let dictation: ScriptedRecognizer?
        let precise: ScriptedRecognizer?
        let clock: TestClock
        let collector: OutputCollector
    }

    private func makeRig(
        dual: Bool, precise: Bool = false,
        prepare: (ScriptedRecognizer, ScriptedRecognizer?) async -> Void = { _, _ in },
        preparePrecise: (ScriptedRecognizer?) async -> Void = { _ in }
    ) async throws -> Rig {
        let speech = ScriptedRecognizer()
        let dictation = dual ? ScriptedRecognizer() : nil
        let preciseRecognizer = precise ? ScriptedRecognizer() : nil
        await prepare(speech, dictation)
        await preparePrecise(preciseRecognizer)
        let clock = TestClock()
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: dictation, precise: preciseRecognizer,
            inputFormat: ScriptedRecognizer.format, tickMS: 10, nowMS: { clock.now })
        let collector = OutputCollector()
        let stream = try await transcriber.start()
        Task { await collector.run(stream) }
        return Rig(
            transcriber: transcriber, speech: speech, dictation: dictation, precise: preciseRecognizer, clock: clock,
            collector: collector)
    }

    /// `AudioLevel.dbfs`が測れない形式（float32 / int16以外）の小片
    private static func makeUnmeasurableBuffer(frames: Int) -> sending AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        return buffer
    }

    private static func makeBuffer(frames: Int, amplitude: Float = 0) -> sending AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: ScriptedRecognizer.format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        if amplitude != 0, let channel = buffer.floatChannelData?[0] {
            for index in 0..<frames { channel[index] = amplitude }
        }
        return buffer
    }

    func testVolatilePrimaryAndPairedCandidatesFlowThrough() async throws {
        let rig = try await makeRig(dual: true)

        await rig.speech.emit("こんに", 0, 500, final: false)
        await rig.speech.emit("こんにちは", 0, 1_000, final: true)
        await rig.dictation?.emit("こんにちは", 0, 1_100, final: true)

        let paired = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(paired)
        let volatile = await rig.collector.volatileTexts
        let primaries = await rig.collector.primaryCount
        let readies = await rig.collector.readies
        XCTAssertEqual(volatile, ["こんに"])
        XCTAssertEqual(primaries, 1)
        XCTAssertEqual(readies.count, 1)
        XCTAssertEqual(readies.first?.secondaries.map(\.engine), [.dictation])
        try await rig.transcriber.finish()
    }

    func testPrimaryWithoutDictationIsReleasedAfterWaitByTick() async throws {
        let rig = try await makeRig(dual: true)
        await rig.speech.emit("Sだけ", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }

        rig.clock.advance(toMS: 4_000)

        let released = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(released)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.count, 1)
        XCTAssertEqual(readies.first?.secondaries.count, 0)
        try await rig.transcriber.finish()
        let after = await rig.collector.readies
        XCTAssertEqual(after.count, 1, "finishで同じprimaryが2回出ない")
    }

    func testFinishReleasesPendingPrimariesAndClosesTheStream() async throws {
        let rig = try await makeRig(dual: true)
        await rig.speech.emit("一つ目", 0, 1_000, final: true)
        await rig.speech.emit("二つ目", 2_000, 3_000, final: true)
        let seen = await rig.collector.waitUntil { outputs in
            outputs.filter { if case .primary = $0 { true } else { false } }.count == 2
        }
        XCTAssertTrue(seen)

        try await rig.transcriber.finish()

        let closed = await rig.collector.waitUntilEnded()
        XCTAssertTrue(closed)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.map(\.primary.text), ["一つ目", "二つ目"])
    }

    func testSingleModeNeverHasSecondaries() async throws {
        let rig = try await makeRig(dual: false)

        await rig.speech.emit("Sだけで認識", 0, 1_000, final: true)

        let released = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(released)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.count, 1)
        XCTAssertEqual(readies.first?.secondaries.count, 0)
        let mode = await rig.transcriber.activeMode()
        XCTAssertEqual(mode, .single)
        try await rig.transcriber.finish()
    }

    func testVolatileOverDigitalSilenceIsNotShownAndLoudAudioShowsIt() async throws {
        let rig = try await makeRig(dual: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 0)
        await rig.speech.emit("幻の文", 0, 1_000, final: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000, amplitude: 0.1), at: 16_000)
        await rig.speech.emit("本物の声", 1_000, 2_000, final: false)

        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        XCTAssertEqual(volatile, ["本物の声"])
        try await rig.transcriber.finish()
    }

    func testVolatileIsJudgedAgainstTheFedTimeWhenFeedDoesNotStartAtZero() async throws {
        let rig = try await makeRig(dual: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 10)
        await rig.speech.emit("幻の文", 10_000, 11_000, final: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000, amplitude: 0.1), at: 16_000 * 11)
        await rig.speech.emit("本物の声", 11_000, 12_000, final: false)

        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        XCTAssertEqual(volatile, ["本物の声"])
        try await rig.transcriber.finish()
    }

    func testDictationVolatileIsJudgedByTheSameLevels() async throws {
        let rig = try await makeRig(dual: true)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 0)
        await rig.dictation?.emit("幻の文", 0, 1_000, final: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000, amplitude: 0.1), at: 16_000)
        await rig.dictation?.emit("本物の声", 1_000, 2_000, final: false)

        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        XCTAssertEqual(volatile, ["本物の声"])
        try await rig.transcriber.finish()
    }

    func testVolatileIsShownWhenTheFedFormatCannotBeMeasured() async throws {
        let rig = try await makeRig(dual: false)
        await rig.transcriber.feed(Self.makeUnmeasurableBuffer(frames: 16_000), at: 0)
        await rig.speech.emit("測れない", 0, 1_000, final: false)

        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        XCTAssertEqual(volatile, ["測れない"])
        try await rig.transcriber.finish()
    }

    func testFinalOverDigitalSilenceIsStillEmitted() async throws {
        let rig = try await makeRig(dual: false)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 0)

        await rig.speech.emit("確定は消さない", 0, 1_000, final: true)

        let ready = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(ready)
        let primaries = await rig.collector.primaryCount
        XCTAssertEqual(primaries, 1)
        try await rig.transcriber.finish()
    }

    func testFeedSendsTheSameAudioToBothRecognizers() async throws {
        let rig = try await makeRig(dual: true)

        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 0)
        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 1_600)

        let speechFrames = await rig.speech.fedFrames
        let dictationFrames = await rig.dictation?.fedFrames
        XCTAssertEqual(speechFrames, 3_200)
        XCTAssertEqual(dictationFrames, 3_200)
        try await rig.transcriber.finish()
    }

    /// 遅れた暫定結果を、時計を進めながら1件ずつ処理させる（処理の完了を出力で待つので、時計の読みが決まる）
    private func emitLaggingResults(
        _ recognizer: ScriptedRecognizer?, rig: Rig, atMS times: [Int64], resultEndMS: Int64,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for time in times {
            rig.clock.advance(toMS: time)
            await recognizer?.emit("遅れた結果\(time)", 0, resultEndMS, final: false)
            let target = "遅れた結果\(time)"
            let processed = await rig.collector.waitUntil { outputs in
                outputs.contains { if case .volatile(let text) = $0 { text == target } else { false } }
                    || outputs.contains { if case .log = $0 { true } else { false } }
            }
            XCTAssertTrue(processed, "\(target)が処理されないまま待ちが尽きた", file: file, line: line)
        }
    }

    func testDegradesToSingleWhenDictationLagsForThirtySeconds() async throws {
        let rig = try await makeRig(dual: true)
        // 流した音声は60秒。Dの結果は10秒より遅れた位置のまま、30秒かけて届き続ける
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 59)

        await emitLaggingResults(rig.dictation, rig: rig, atMS: [0, 10_000, 20_000], resultEndMS: 20_000)
        let before = await rig.transcriber.activeMode()
        XCTAssertEqual(before, .dual)
        await emitLaggingResults(rig.dictation, rig: rig, atMS: [30_000], resultEndMS: 21_000)

        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)
        let mode = await rig.transcriber.activeMode()
        XCTAssertEqual(mode, .single)
        let cancelled = await rig.dictation?.cancelled
        XCTAssertEqual(cancelled, true)
        try await rig.transcriber.finish()
    }

    func testDegradesToSingleWhenSpeechLagsAndStopsDictationOnly() async throws {
        let rig = try await makeRig(dual: true)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 59)

        await emitLaggingResults(rig.speech, rig: rig, atMS: [0, 10_000, 20_000, 30_000], resultEndMS: 20_000)

        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)
        let mode = await rig.transcriber.activeMode()
        let dictationCancelled = await rig.dictation?.cancelled
        let speechCancelled = await rig.speech.cancelled
        XCTAssertEqual(mode, .single)
        XCTAssertEqual(dictationCancelled, true)
        XCTAssertFalse(speechCancelled, "Sは止めない")
        try await rig.transcriber.finish()
    }

    func testSilenceBetweenLaggingResultsDoesNotDegrade() async throws {
        let rig = try await makeRig(dual: true)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 59)

        // 遅れて届いた結果の後に40秒の無音（結果なし）。無音明けの結果で、遅れが続いていたと数えない
        await emitLaggingResults(rig.dictation, rig: rig, atMS: [0, 40_000], resultEndMS: 20_000)

        let mode = await rig.transcriber.activeMode()
        let cancelled = await rig.dictation?.cancelled
        XCTAssertEqual(mode, .dual)
        XCTAssertEqual(cancelled, false)
        try await rig.transcriber.finish()
    }

    func testDegradationReleasesWaitingPrimaryWithoutWaitingForTheTimeout() async throws {
        let rig = try await makeRig(dual: true)
        await rig.speech.emit("待っている", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }

        await rig.dictation?.endStream()

        let released = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(released, "時計を進めていないのに出る")
        try await rig.transcriber.finish()
    }

    func testPrimaryAfterDegradationIsReleasedImmediately() async throws {
        let rig = try await makeRig(dual: true)
        await rig.dictation?.endStream()
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }

        await rig.speech.emit("降格後", 0, 1_000, final: true)

        let released = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(released)
        try await rig.transcriber.finish()
    }

    func testDictationStreamEndingMidwayDegradesAndLogs() async throws {
        let rig = try await makeRig(dual: true)

        await rig.dictation?.endStream()

        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)
        let mode = await rig.transcriber.activeMode()
        XCTAssertEqual(mode, .single)
        let errors = await rig.collector.errors
        XCTAssertTrue(errors.isEmpty, "Dだけが死んでもエラーにしない")
        try await rig.transcriber.finish()
    }

    func testSpeechStreamEndingMidwayEmitsError() async throws {
        let rig = try await makeRig(dual: true)

        await rig.speech.endStream()

        let errored = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .error = $0 { true } else { false } }
        }
        XCTAssertTrue(errored)
        try await rig.transcriber.finish()
    }

    func testNormalFinishAndCancelDoNotEmitErrorOrDegrade() async throws {
        let finishing = try await makeRig(dual: true)
        try await finishing.transcriber.finish()
        _ = await finishing.collector.waitUntilEnded()
        let cancelling = try await makeRig(dual: true)
        await cancelling.transcriber.cancel()
        _ = await cancelling.collector.waitUntilEnded()

        let finishErrors = await finishing.collector.errors
        let finishLogs = await finishing.collector.logs
        let cancelErrors = await cancelling.collector.errors
        let cancelLogs = await cancelling.collector.logs
        XCTAssertTrue(finishErrors.isEmpty && finishLogs.isEmpty)
        XCTAssertTrue(cancelErrors.isEmpty && cancelLogs.isEmpty)
    }

    func testDictationStartFailureFallsBackToSingleAndKeepsSpeechRunning() async throws {
        struct Boom: Error {}
        let rig = try await makeRig(dual: true) { _, dictation in await dictation?.setStartError(Boom()) }

        let mode = await rig.transcriber.activeMode()
        XCTAssertEqual(mode, .single)
        let dictationCancelled = await rig.dictation?.cancelled
        XCTAssertEqual(dictationCancelled, true, "始め損ねたDは後始末する")
        let speechCancelled = await rig.speech.cancelled
        XCTAssertFalse(speechCancelled)
        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)

        await rig.speech.emit("Sだけで続く", 0, 1_000, final: true)
        let released = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        XCTAssertTrue(released, "待たずに出る")
        try await rig.transcriber.finish()
    }

    func testSpeechStartFailureThrowsAndCleansUpDictationAndOutput() async throws {
        struct Boom: Error {}
        let speech = ScriptedRecognizer()
        let dictation = ScriptedRecognizer()
        await speech.setStartError(Boom())
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: dictation, inputFormat: ScriptedRecognizer.format,
            tickMS: 10, nowMS: { 0 })

        do {
            _ = try await transcriber.start()
            XCTFail("Sが始まらなければ投げる")
        } catch {
            XCTAssertTrue(error is Boom)
        }
        let dictationCancelled = await dictation.cancelled
        XCTAssertTrue(dictationCancelled)
    }

    func testFinishAfterDegradationReleasesEachPrimaryOnceAndClosesTheStream() async throws {
        let rig = try await makeRig(dual: true)
        await rig.speech.emit("降格前", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }
        await rig.dictation?.endStream()
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .candidatesReady = $0 { true } else { false } }
        }
        await rig.speech.emit("降格後", 2_000, 3_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.filter { if case .primary = $0 { true } else { false } }.count == 2
        }

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.map(\.primary.text), ["降格前", "降格後"])
        let speechFinished = await rig.speech.finished
        XCTAssertTrue(speechFinished)
    }

    func testFeedAfterFinishIsDropped() async throws {
        let rig = try await makeRig(dual: true)
        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 0)
        try await rig.transcriber.finish()

        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 1_600)

        let speechFrames = await rig.speech.fedFrames
        let dictationFrames = await rig.dictation?.fedFrames
        XCTAssertEqual(speechFrames, 1_600)
        XCTAssertEqual(dictationFrames, 1_600)
    }

    func testSpeechFinishFailureIsThrownAfterOutputIsClosed() async throws {
        struct Boom: Error {}
        let rig = try await makeRig(dual: true)
        await rig.speech.setFinishError(Boom())

        do {
            try await rig.transcriber.finish()
            XCTFail("Sの失敗は投げる")
        } catch {
            XCTAssertTrue(error is Boom)
        }
        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
    }

    func testCancelStopsBothAndStillReleasesPrimaries() async throws {
        let rig = try await makeRig(dual: true)
        await rig.speech.emit("途中", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }

        await rig.transcriber.cancel()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let speechCancelled = await rig.speech.cancelled
        let dictationCancelled = await rig.dictation?.cancelled
        let readies = await rig.collector.readies
        XCTAssertTrue(speechCancelled)
        XCTAssertEqual(dictationCancelled, true)
        XCTAssertEqual(readies.count, 1)
    }

    // MARK: 確定S（precise）

    func testFeedsSameAudioToAllThree() async throws {
        let rig = try await makeRig(dual: true, precise: true)

        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 0)
        await rig.transcriber.feed(Self.makeBuffer(frames: 1_600), at: 1_600)

        let speechFrames = await rig.speech.fedFrames
        let dictationFrames = await rig.dictation?.fedFrames
        let preciseFrames = await rig.precise?.fedFrames
        XCTAssertEqual(speechFrames, 3_200)
        XCTAssertEqual(dictationFrames, 3_200)
        XCTAssertEqual(preciseFrames, 3_200)
        try await rig.transcriber.finish()
    }

    func testPreciseStartFailureFallsBackToFastAsPrimary() async throws {
        struct Boom: Error {}
        let rig = try await makeRig(dual: false, precise: true, preparePrecise: { await $0?.setStartError(Boom()) })

        let active = await rig.transcriber.activePrecise()
        XCTAssertFalse(active)
        let preciseCancelled = await rig.precise?.cancelled
        XCTAssertEqual(preciseCancelled, true, "始め損ねた確定Sは後始末する")
        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)
        let logs = await rig.collector.logs
        XCTAssertEqual(logs.count, 1)

        await rig.speech.emit("速報の確定", 0, 1_000, final: true)
        let promoted = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }
        XCTAssertTrue(promoted, "速報Sの確定がL1になる")
        try await rig.transcriber.finish()
    }

    func testFastFinalWaitsInTheQueueWhilePreciseIsActive() async throws {
        let rig = try await makeRig(dual: false, precise: true)

        await rig.speech.emit("速報の確定", 0, 1_000, final: true)
        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        let primaries = await rig.collector.primaryCount
        XCTAssertEqual(volatile, ["速報の確定"])
        XCTAssertEqual(primaries, 0)
        try await rig.transcriber.finish()
    }

    func testPreciseStreamEndDemotes() async throws {
        let rig = try await makeRig(dual: false, precise: true)
        await rig.speech.emit("並びの速報", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        await rig.precise?.endStream()

        let promoted = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }
        XCTAssertTrue(promoted, "並びの速報の確定がL1として出る")
        let active = await rig.transcriber.activePrecise()
        XCTAssertFalse(active)
        let logged = await rig.collector.logs
        XCTAssertEqual(logged.count, 1)
        let errors = await rig.collector.errors
        XCTAssertTrue(errors.isEmpty, "確定Sだけが死んでもエラーにしない")

        await rig.speech.emit("降格後の速報", 2_000, 3_000, final: true)
        let direct = await rig.collector.waitUntil { outputs in
            outputs.filter { if case .primary = $0 { true } else { false } }.count == 2
        }
        XCTAssertTrue(direct, "降格後は速報の確定がそのままL1")
        try await rig.transcriber.finish()
    }

    func testPreciseSilenceForTwentyFiveSecondsDemotes() async throws {
        let rig = try await makeRig(dual: false, precise: true)
        rig.clock.advance(toMS: 0)
        await rig.speech.emit("覆われない速報", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        rig.clock.advance(toMS: 24_000)
        try await Task.sleep(for: .milliseconds(100))
        let at24 = await rig.transcriber.activePrecise()
        XCTAssertTrue(at24, "24秒では降格しない")

        rig.clock.advance(toMS: 25_000)
        let demoted = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }
        XCTAssertTrue(demoted)
        let at25 = await rig.transcriber.activePrecise()
        XCTAssertFalse(at25)
        let preciseCancelled = await rig.precise?.cancelled
        XCTAssertEqual(preciseCancelled, true)
        try await rig.transcriber.finish()
    }

    /// 確定Sの結果を、時計を進めながら1件ずつ処理させる。確定の結果ごとにL1が1件出るので、それで処理の完了を待つ
    private func emitPreciseFinals(
        rig: Rig, atMS times: [Int64], resultEndMS: Int64, alreadyProcessed: Int = 0,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        for (index, time) in times.enumerated() {
            rig.clock.advance(toMS: time)
            await rig.precise?.emit("確定\(time)", 0, resultEndMS, final: true)
            let expected = alreadyProcessed + index + 1
            let processed = await rig.collector.waitUntil { outputs in
                outputs.filter { if case .primary = $0 { true } else { false } }.count == expected
            }
            XCTAssertTrue(processed, "確定\(time)が処理されない", file: file, line: line)
        }
    }

    func testPreciseLagDemotesWithItsOwnThreshold() async throws {
        let rig = try await makeRig(dual: false, precise: true)
        // 流した音声は60秒。確定Sの結果は末尾から21秒遅れた位置のまま、30秒かけて届き続ける
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 59)

        await emitPreciseFinals(rig: rig, atMS: [0, 10_000, 20_000], resultEndMS: 39_000)
        let before = await rig.transcriber.activePrecise()
        XCTAssertTrue(before)
        await emitPreciseFinals(rig: rig, atMS: [30_000], resultEndMS: 39_000, alreadyProcessed: 3)

        let logged = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }
        XCTAssertTrue(logged)
        let after = await rig.transcriber.activePrecise()
        XCTAssertFalse(after)
        let cancelled = await rig.precise?.cancelled
        XCTAssertEqual(cancelled, true)
        try await rig.transcriber.finish()
    }

    func testPreciseLagOfFifteenSecondsDoesNotDemote() async throws {
        let rig = try await makeRig(dual: false, precise: true)
        await rig.transcriber.feed(Self.makeBuffer(frames: 16_000), at: 16_000 * 59)

        // Dの閾値（10秒）なら降格する遅れ。確定Sの閾値（20秒）では降格しない
        await emitPreciseFinals(rig: rig, atMS: [0, 10_000, 20_000, 30_000, 40_000], resultEndMS: 45_000)

        let active = await rig.transcriber.activePrecise()
        XCTAssertTrue(active)
        let logs = await rig.collector.logs
        XCTAssertTrue(logs.isEmpty)
        try await rig.transcriber.finish()
    }

    func testFinishDrainsPrecise() async throws {
        let rig = try await makeRig(
            dual: true, precise: true, preparePrecise: { await $0?.setLastFinal("最後の確定", 0, 1_500) })
        await rig.speech.emit("速報の確定", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.map(\.primary.text), ["最後の確定"])
        let primaries = await rig.collector.primaryCount
        XCTAssertEqual(primaries, 1, "確定Sに覆われた速報の確定はL1にならない")
        let preciseFinished = await rig.precise?.finished
        XCTAssertEqual(preciseFinished, true)
    }

    func testFinishAfterPreciseDemotionStillReleasesQueuedFastOnce() async throws {
        let rig = try await makeRig(dual: true, precise: true)
        await rig.speech.emit("並びの速報", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }
        await rig.precise?.endStream()
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let readies = await rig.collector.readies
        XCTAssertEqual(readies.map(\.primary.text), ["並びの速報"])
    }

    func testDictationVolatileReturnsToTheDisplayAfterPreciseDemotion() async throws {
        let rig = try await makeRig(dual: true, precise: true)
        await rig.precise?.endStream()
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .log = $0 { true } else { false } }
        }

        await rig.dictation?.emit("Dの暫定", 0, 500, final: false)

        let shown = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }
        XCTAssertTrue(shown)
        let volatile = await rig.collector.volatileTexts
        XCTAssertEqual(volatile, ["Dの暫定"])
        try await rig.transcriber.finish()
    }

    func testWithoutPreciseBehavesAsBefore() async throws {
        let rig = try await makeRig(dual: true)

        await rig.speech.emit("速報がそのままL1", 0, 1_000, final: true)

        let promoted = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }
        XCTAssertTrue(promoted)
        let active = await rig.transcriber.activePrecise()
        XCTAssertFalse(active)
        try await rig.transcriber.finish()
    }

    /// 並びに速報の確定を1件置いた状態にする
    private func queueFast(_ rig: Rig) async {
        await rig.speech.emit("並びの速報", 0, 1_000, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .volatile = $0 { true } else { false } }
        }
    }

    func testFinishWhenPreciseClosesWithoutFinalReleasesQueuedFastOnce() async throws {
        let rig = try await makeRig(dual: true, precise: true)
        await queueFast(rig)

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let primaries = await rig.collector.primaryCount
        let readies = await rig.collector.readies
        XCTAssertEqual(primaries, 1, "確定Sが覆わなかった速報の確定はL1になる")
        XCTAssertEqual(readies.map(\.primary.text), ["並びの速報"])
    }

    func testFinishWhenPreciseFinishThrowsReleasesQueuedFastOnce() async throws {
        struct Boom: Error {}
        let rig = try await makeRig(dual: true, precise: true, preparePrecise: { await $0?.setFinishError(Boom()) })
        await queueFast(rig)

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let primaries = await rig.collector.primaryCount
        let readies = await rig.collector.readies
        XCTAssertEqual(primaries, 1)
        XCTAssertEqual(readies.map(\.primary.text), ["並びの速報"])
    }

    func testFinishAfterPreciseCoveredEverythingAddsNoExtraPrimary() async throws {
        let rig = try await makeRig(dual: true, precise: true)
        await queueFast(rig)
        await rig.precise?.emit("確定", 0, 1_200, final: true)
        _ = await rig.collector.waitUntil { outputs in
            outputs.contains { if case .primary = $0 { true } else { false } }
        }

        try await rig.transcriber.finish()

        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended)
        let primaries = await rig.collector.primaryCount
        let readies = await rig.collector.readies
        XCTAssertEqual(primaries, 1)
        XCTAssertEqual(readies.map(\.primary.text), ["確定"])
    }
}
