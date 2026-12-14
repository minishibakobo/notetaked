import AVFoundation
import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// capture-daemonが書いた生音声のファイルを読む入力（`.tail`）。偽の認識で回すので、Speechが使えないiOSシミュレーターでも走る。
/// 本物のSpeechでの確認は`SourceLaneTailSpeechTests`
final class SourceLaneTailTests: XCTestCase {
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [SourceLane.Event] = []

        func append(_ event: SourceLane.Event) { lock.withLock { events.append(event) } }

        var pieces: [SourceLane.Piece] {
            lock.withLock { events.compactMap { if case .l1(let p) = $0 { p } else { nil } } }
        }

        var candidates: [(id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate])] {
            lock.withLock {
                events.compactMap {
                    if case .candidatesReady(let id, let primary, let secondaries) = $0 { (id, primary, secondaries) } else { nil }
                }
            }
        }

        var failures: [LiveFailure] {
            lock.withLock { events.compactMap { if case .failure(let f) = $0 { f } else { nil } } }
        }

        var logs: [String] {
            lock.withLock { events.compactMap { if case .log(let m) = $0 { m } else { nil } } }
        }

        func waitUntil(timeout: TimeInterval = 5, _ predicate: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate() { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return predicate()
        }
    }

    private struct Rig {
        let lane: SourceLane
        let speech: ScriptedRecognizer
        let dictation: ScriptedRecognizer
        let collector: Collector
        let pcmURL: URL
        let metaURL: URL
    }

    private let anchorMS: Int64 = 1_800_000_000_000
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lane-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func append(_ data: Data, to url: URL) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url)
            return
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func appendAudio(_ rig: Rig, samples: Int, amplitude: Float = 0.1) throws {
        try append(CapturePCM.encode([Float](repeating: amplitude, count: samples)), to: rig.pcmURL)
    }

    private func appendMeta(_ rig: Rig, _ line: CaptureMetaLine) throws {
        try append(Data((try line.encodedLine() + "\n").utf8), to: rig.metaURL)
    }

    private func makeRig(
        source: Source = .system, startAtEnd: Bool = false,
        inputDevice: InputDevice = .system
    ) throws -> Rig {
        let speech = ScriptedRecognizer()
        let dictation = ScriptedRecognizer()
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: dictation, inputFormat: ScriptedRecognizer.format, tickMS: 10, nowMS: { 0 })
        let pcmURL = CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: source)
        let metaURL = CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source)
        let lane = try SourceLane(
            configuration: .init(
                source: source, captureDirectory: directory, inputDevice: inputDevice,
                inputMode: .tail(pcmURL: pcmURL, metaURL: metaURL, startAtEnd: startAtEnd),
                priority: source == .mic ? .mic : .watch),
            transcriber: transcriber)
        return Rig(
            lane: lane, speech: speech, dictation: dictation, collector: Collector(), pcmURL: pcmURL, metaURL: metaURL)
    }

    private func startLane(_ rig: Rig) async throws {
        try await rig.lane.open()
        let collector = rig.collector
        try await rig.lane.start { collector.append($0) }
    }

    private func speak(_ rig: Rig, _ text: String, _ startMS: Int64, _ endMS: Int64) async {
        await rig.speech.emit(text, startMS, endMS, final: true)
        await rig.dictation.emit(text, startMS, endMS, final: true)
    }

    private func waitForFed(_ rig: Rig, frames: Int) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if await rig.speech.fedFrames >= frames { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await rig.speech.fedFrames >= frames
    }

    func testPiecesAndTheirFusionCandidatesGetWallClockTimesFromTheMetaAnchors() async throws {
        let rig = try makeRig()
        try appendAudio(rig, samples: 48_000)
        try appendMeta(rig, .anchor(CaptureAnchor(sample: 0, ms: anchorMS)))
        try await startLane(rig)
        let fed = await waitForFed(rig, frames: 48_000)
        await speak(rig, "テスト", 1_000, 2_000)
        let finished = await rig.collector.waitUntil { !rig.collector.candidates.isEmpty }
        await rig.lane.stop()

        XCTAssertTrue(fed)
        XCTAssertTrue(finished)
        let piece = try XCTUnwrap(rig.collector.pieces.first)
        XCTAssertEqual(piece.startMS, anchorMS + 1_000)
        XCTAssertEqual(piece.endMS, anchorMS + 2_000)
        XCTAssertEqual(piece.input, .system, "metaに機器の記録が無い発話は、laneの入力機器")
        XCTAssertGreaterThan(piece.levelDBFS, -60, "発話の範囲の生音声から音量を求める")
        let candidate = try XCTUnwrap(rig.collector.candidates.first { $0.id == piece.id })
        XCTAssertEqual(candidate.primary.startMS, piece.startMS, "合成の入力の主候補の時刻も、確定のsegと同じ壁時計")
        XCTAssertEqual(candidate.primary.endMS, piece.endMS)
        XCTAssertEqual(candidate.secondaries.map(\.startMS), [anchorMS + 1_000])
    }

    func testPiecesCarryTheirRunsOnTheSameWallClockAsTheSegment() async throws {
        let rig = try makeRig()
        try appendAudio(rig, samples: 48_000)
        try appendMeta(rig, .anchor(CaptureAnchor(sample: 0, ms: anchorMS)))
        try await startLane(rig)
        _ = await waitForFed(rig, frames: 48_000)
        let runs = [
            TranscriptRun(text: "テ", startMS: 1_000, endMS: 1_400), TranscriptRun(text: "スト", startMS: 1_400, endMS: 2_000),
        ]
        await rig.speech.emit("テスト", 1_000, 2_000, final: true, runs: runs)
        await rig.dictation.emit("テスト", 1_000, 2_000, final: true)
        _ = await rig.collector.waitUntil { !rig.collector.pieces.isEmpty }
        await rig.lane.stop()

        let piece = try XCTUnwrap(rig.collector.pieces.first)
        XCTAssertEqual(
            piece.runs,
            [
                TranscriptRun(text: "テ", startMS: anchorMS + 1_000, endMS: anchorMS + 1_400),
                TranscriptRun(text: "スト", startMS: anchorMS + 1_400, endMS: anchorMS + 2_000),
            ])
        XCTAssertEqual(piece.runs.first?.startMS, piece.startMS, "runの壁時計は、segの開始・終了と同じ変換")
        XCTAssertEqual(piece.runs.last?.endMS, piece.endMS)
    }

    func testAnInputDeviceRecordedInTheMetaWinsOverTheLanesFallback() async throws {
        let rig = try makeRig(source: .mic, inputDevice: InputDevice(name: "予備", uid: "fallback", spatial: false))
        let recorded = InputDevice(name: "AirPods", uid: "airpods", spatial: false)
        try appendAudio(rig, samples: 32_000)
        try appendMeta(rig, .anchor(CaptureAnchor(sample: 0, ms: anchorMS)))
        try appendMeta(rig, .device(sample: 0, device: recorded))
        try await startLane(rig)
        _ = await waitForFed(rig, frames: 32_000)
        await speak(rig, "テスト", 0, 1_000)
        _ = await rig.collector.waitUntil { !rig.collector.pieces.isEmpty }
        await rig.lane.stop()

        XCTAssertEqual(rig.collector.pieces.first?.input, recorded)
    }

    func testStartingAtTheEndOfTheFileLeavesEarlierAudioOutAndShiftsTimesByThatMuch() async throws {
        let rig = try makeRig(startAtEnd: true)
        try appendAudio(rig, samples: 32_000)
        try appendMeta(rig, .anchor(CaptureAnchor(sample: 0, ms: anchorMS)))
        try await startLane(rig)
        try appendAudio(rig, samples: 16_000)
        let fed = await waitForFed(rig, frames: 16_000)
        await speak(rig, "続き", 0, 1_000)
        _ = await rig.collector.waitUntil { !rig.collector.pieces.isEmpty }
        await rig.lane.stop()

        XCTAssertTrue(fed)
        let fedFrames = await rig.speech.fedFrames
        XCTAssertEqual(fedFrames, 16_000, "開いた時点より前の音声は、文字起こしへ渡さない")
        let piece = try XCTUnwrap(rig.collector.pieces.first)
        XCTAssertEqual(piece.startMS, anchorMS + 2_000, "文字起こしの0msは、引き継いだ位置（2秒目）")
        XCTAssertEqual(piece.endMS, anchorMS + 3_000)
    }

    func testStoppingBeforeAnyAudioArrivesFinishesWithoutAFailure() async throws {
        let rig = try makeRig(source: .mic)
        try await startLane(rig)
        try await Task.sleep(for: .milliseconds(300))
        await rig.lane.stop()

        XCTAssertTrue(rig.collector.failures.isEmpty, "自分で止めた時は、文字起こしが止まった失敗として伝えない")
        let speechFinished = await rig.speech.finished
        let speechCancelled = await rig.speech.cancelled
        XCTAssertTrue(speechFinished, "停止は打ち切りではなく、出し切る（finish）")
        XCTAssertFalse(speechCancelled)
    }

    func testStopFeedsTheAudioTheDaemonWroteSinceTheLastPollBeforeFinishing() async throws {
        let rig = try makeRig(source: .mic)
        try await startLane(rig)
        try appendAudio(rig, samples: 1_600)
        await rig.lane.stop()

        let fedFrames = await rig.speech.fedFrames
        XCTAssertEqual(fedFrames, 1_600)
    }

    func testAPieceWithoutATimeAnchorIsDroppedWithALogThatHasNoBody() async throws {
        let rig = try makeRig()
        try appendAudio(rig, samples: 32_000)
        try await startLane(rig)
        _ = await waitForFed(rig, frames: 32_000)
        await speak(rig, "ひみつの本文", 0, 1_000)
        let logged = await rig.collector.waitUntil { !rig.collector.logs.isEmpty }
        await rig.lane.stop()

        XCTAssertTrue(logged)
        XCTAssertTrue(rig.collector.pieces.isEmpty)
        XCTAssertTrue(rig.collector.candidates.isEmpty, "確定を出せなかった発話の合成の入力は捨てる")
        XCTAssertFalse(rig.collector.logs.contains { $0.contains("ひみつの本文") }, "本文はlogへ出さない")
        XCTAssertTrue(rig.collector.logs.contains { $0.contains("時刻の基準点が無い") })
    }

    func testTailNeverWritesRawAudioAndRefusesFeed() async throws {
        let rig = try makeRig()
        try appendAudio(rig, samples: 16_000, amplitude: 0.25)
        let before = try Data(contentsOf: rig.pcmURL)
        try await startLane(rig)
        let accepted = await rig.lane.feed(samples: [Float](repeating: 0.5, count: 1_600), bufferStartMS: anchorMS)
        await rig.lane.stop()

        XCTAssertNil(accepted)
        XCTAssertEqual(try Data(contentsOf: rig.pcmURL), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.metaURL.path))
    }

    func testALaneRejectsAnInputThatIsNotSixteenKilohertz() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let transcriber = DualLiveRecognizer(
            speech: ScriptedRecognizer(format: format), dictation: nil, inputFormat: format, tickMS: 10, nowMS: { 0 })
        XCTAssertThrowsError(
            try SourceLane(
                configuration: .init(
                    source: .system, captureDirectory: directory, inputDevice: .system,
                    inputMode: .tail(
                        pcmURL: directory.appendingPathComponent("system.pcm"),
                        metaURL: directory.appendingPathComponent("system.meta.jsonl"), startAtEnd: false)),
                transcriber: transcriber)
        ) { XCTAssertEqual($0 as? SourceLaneError, .unsupportedSampleRate(48_000)) }
    }
}
