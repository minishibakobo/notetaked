import AVFoundation
import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// iPhoneの単独収録と同じ組み立て（`LiveRecordingSession`（lane 1本） + `FusionService` + `DualLiveRecognizer`）を、
/// 偽の認識で回す。Speechが使えないiOSシミュレーターでも走る。本物のSpeechの経路は`DualLiveRecognizerSpeechTests`が持つ
final class MobileStyleSessionTests: XCTestCase {
    private actor EventCollector {
        private(set) var events: [LiveRecordingEvent] = []
        private(set) var ended = false

        func run(_ stream: AsyncStream<LiveRecordingEvent>) async {
            for await event in stream { events.append(event) }
            ended = true
        }

        func waitUntil(timeout: TimeInterval = 5, _ predicate: @Sendable ([LiveRecordingEvent]) -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate(events) { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return predicate(events)
        }

        func waitUntilEnded(timeout: TimeInterval = 5) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline, !ended { try? await Task.sleep(for: .milliseconds(5)) }
            return ended
        }

        var utterances: [Utterance] { events.compactMap { if case .utterance(let u) = $0 { u } else { nil } } }
        var logs: [String] { events.compactMap { if case .log(let t) = $0 { t } else { nil } } }
    }

    private struct Rig {
        let pipeline: LiveRecordingSession
        let speech: ScriptedRecognizer
        let dictation: ScriptedRecognizer
        let collector: EventCollector
        let documents: URL
        let captureDirectory: URL
        let prefix: String

        func file(_ suffix: String) -> URL { documents.appendingPathComponent("\(prefix).\(suffix)") }
        func text(_ suffix: String) throws -> String { try String(contentsOf: file(suffix), encoding: .utf8) }
        func records() throws -> [Record] {
            SessionTranscript.records(timedText: try text("timed.jsonl"))
        }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mobile-style-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private let input = InputDevice(name: "iPhoneのマイク", uid: "iphone-mic", spatial: false)

    private func makeRig(
        prefix: String = "2026-12-11_153045-iphone", source: Source = .mic, platform: Platform = .ios,
        priority: FusionQueuePolicy.Priority = .mic, fusion: FusionService,
        drainTimeout: Duration = .seconds(5),
        direction: (@Sendable (Int64, Int64) async -> Direction?)? = nil,
        prepareCapture: (URL) throws -> Void = { _ in }
    ) async throws -> Rig {
        let speech = ScriptedRecognizer()
        let dictation = ScriptedRecognizer()
        let clock = TestClock()
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: dictation, inputFormat: ScriptedRecognizer.format, tickMS: 10,
            nowMS: { clock.now })
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let captureDirectory = root.appendingPathComponent("capture/\(prefix)", isDirectory: true)
        try FileManager.default.createDirectory(at: captureDirectory, withIntermediateDirectories: true)
        try prepareCapture(captureDirectory)
        let pipeline = try makeSingleLaneSession(
            prefix: prefix, outputDirectory: documents, captureDirectory: captureDirectory, source: source,
            platform: platform, glossary: Glossary(terms: ["Notetake"]), priority: priority, input: input,
            drainTimeout: drainTimeout, direction: direction, transcriber: transcriber, fusion: fusion)
        try await pipeline.begin()
        let collector = EventCollector()
        let stream = pipeline.events
        Task { await collector.run(stream) }
        return Rig(
            pipeline: pipeline, speech: speech, dictation: dictation, collector: collector, documents: documents,
            captureDirectory: captureDirectory, prefix: prefix)
    }

    /// 1秒分の音声を流し、S・Dの確定を1組出す
    private func speak(_ rig: Rig, text: String, dictation: String, startMS: Int64 = 1_000_000) async {
        await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: startMS)
        await rig.speech.emit(text, 0, 1_000, final: true)
        await rig.dictation.emit(dictation, 0, 1_100, final: true)
    }

    private func fusing(to text: String, basis: FusionReply.Basis = .mixed) -> FakeFusionModel {
        FakeFusionModel { _ in FusionReply(text: text, basis: basis) }
    }

    func testAnUtteranceIsKeptAsRawAudioLiveTextAndTimedRecordsThenOverwrittenByTheFusedSentence() async throws {
        let model = fusing(to: "こんにちは。")
        let rig = try await makeRig(fusion: FusionService(model: { model }))

        await speak(rig, text: "こんにちは", dictation: "こんにちは。")
        let overwritten = await rig.collector.waitUntil { events in
            events.contains { if case .utterance(let u) = $0 { u.layer == .L2 } else { false } }
        }
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        XCTAssertTrue(overwritten)
        let utterances = await rig.collector.utterances
        XCTAssertEqual(utterances.map(\.text), ["こんにちは", "こんにちは。"])
        XCTAssertEqual(Set(utterances.map(\.id)).count, 1, "L2は同じidの発話を上書きする")
        XCTAssertEqual(utterances.last?.l1Text, "こんにちは")
        XCTAssertEqual(utterances.first?.prefix, rig.prefix)

        // live.txtはL1の文を、Macと同じく1行1発話で持つ
        XCTAssertEqual(try rig.text("live.txt"), "こんにちは\n")
        let records = try rig.records()
        guard case .session(let session) = records.first else { return XCTFail("session recordが先頭に無い") }
        XCTAssertEqual(session.id, rig.prefix)
        XCTAssertEqual(session.owner, "私")
        let devices = records.compactMap { if case .device(let d) = $0 { d } else { nil } }
        XCTAssertEqual(devices.first?.platform, .ios)
        XCTAssertEqual(devices.first?.deviceName, "テストのiPhone")
        let segments = records.compactMap { if case .segment(let s) = $0 { s } else { nil } }
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].layer, .L1)
        XCTAssertEqual(segments[0].platform, .ios)
        XCTAssertEqual(segments[0].source, .mic)
        XCTAssertEqual(segments[0].start, 1_000_000)
        XCTAssertEqual(segments[0].end, 1_001_000)
        XCTAssertEqual(segments[0].input, input)
        XCTAssertEqual(segments[0].session, rig.prefix)
        let revisions = records.compactMap { if case .revision(let r) = $0 { r } else { nil } }
        XCTAssertEqual(revisions.map(\.layer), [.L2])
        XCTAssertEqual(revisions.first?.text, "こんにちは。")
        XCTAssertEqual(revisions.first?.basis, "mixed")
        XCTAssertEqual(revisions.first?.segment, segments[0].id)
        if case .sessionEnd = records.last {} else { XCTFail("session_endが最後に無い") }

        // 生音声はMacと同じ16kHz Float32で、metaのanchorが壁時計に結びつく
        let pcm = try Data(contentsOf: rig.captureDirectory.appendingPathComponent("mic.pcm"))
        XCTAssertEqual(CapturePCM.decode(pcm).count, 16_000)
        let meta = try MetaTailReader(url: rig.captureDirectory.appendingPathComponent("mic.meta.jsonl")).readNew()
        XCTAssertEqual(meta.first, .anchor(CaptureAnchor(sample: 0, ms: 1_000_000)))
        XCTAssertTrue(meta.contains(.device(sample: 0, device: input)))

        // 閉じた収録では、その時点の発話から読み物（final.md）が作られる
        XCTAssertTrue(try rig.text("final.md").contains("こんにちは。"))
    }

    func testWithoutAFusionModelTheUtteranceStaysL1AndTheReasonIsRecorded() async throws {
        let rig = try await makeRig(fusion: FusionService(model: { nil }))

        await speak(rig, text: "こんにちは", dictation: "こんにちは。")
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        let utterances = await rig.collector.utterances
        XCTAssertEqual(utterances.map(\.text), ["こんにちは"], "文が変わらない合成は再送しない")
        let revisions = try rig.records().compactMap { if case .revision(let r) = $0 { r } else { nil } }
        XCTAssertEqual(revisions.first?.kept, "unavailable")
        XCTAssertEqual(revisions.first?.text, "こんにちは")
    }

    func testStopReturnsWithoutWaitingForFusionAndTheLateResultIsAppliedToTheClosedRecording() async throws {
        let model = FakeFusionModel(gateOpen: false) { _ in FusionReply(text: "こんにちは。", basis: .mixed) }
        let rig = try await makeRig(fusion: FusionService(model: { model }))

        await speak(rig, text: "こんにちは", dictation: "こんにちは。")
        await model.waitForCalls(1)
        await rig.pipeline.stop()

        // 停止の時点では、L1だけが書かれ、収録は閉じている
        XCTAssertFalse(try rig.records().contains { if case .revision = $0 { true } else { false } })
        if case .sessionEnd = try rig.records().last {} else { XCTFail("停止の時点でsession_endが無い") }

        await model.openGate()
        await rig.pipeline.settled()

        let records = try rig.records()
        let revisions = records.compactMap { if case .revision(let r) = $0 { r } else { nil } }
        XCTAssertEqual(revisions.map(\.text), ["こんにちは。"])
        XCTAssertTrue(try rig.text("final.md").contains("こんにちは。"), "遅れて届いたL2でfinal.mdも直る")
        let utterances = await rig.collector.utterances
        XCTAssertEqual(utterances.last?.text, "こんにちは。")
        let ended = await rig.collector.waitUntilEnded()
        XCTAssertTrue(ended, "待ち終えたらeventsは閉じる")
    }

    func testResultsThatMissTheDrainDeadlineAreDroppedAndTheRecordingClosesAsL1() async throws {
        let model = FakeFusionModel(gateOpen: false) { _ in FusionReply(text: "こんにちは。", basis: .mixed) }
        let rig = try await makeRig(fusion: FusionService(model: { model }), drainTimeout: .milliseconds(100))

        await speak(rig, text: "こんにちは", dictation: "こんにちは。")
        await model.waitForCalls(1)
        await rig.pipeline.stop()
        await rig.pipeline.settled()
        await model.openGate()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(try rig.records().contains { if case .revision = $0 { true } else { false } })
        let logs = await rig.collector.logs
        XCTAssertTrue(logs.contains { $0.contains("間に合わなかった") }, "\(logs)")
        let utterances = await rig.collector.utterances
        XCTAssertEqual(utterances.map(\.text), ["こんにちは"])
    }

    func testTheMicAndWatchRecordingsShareOneFusionQueueButKeepTheirOwnFiles() async throws {
        let model = FakeFusionModel { request in
            FusionReply(text: request.primary.text + "。", basis: .speech)
        }
        let shared = FusionService(model: { model })
        let mic = try await makeRig(prefix: "2026-12-11_153045-iphone", fusion: shared)
        let watch = try await makeRig(
            prefix: "2026-12-11_153100-watch", source: .watch, platform: .watchos, priority: .watch, fusion: shared)

        await speak(mic, text: "マイクの話", dictation: "マイクの話")
        await speak(watch, text: "ウォッチの話", dictation: "ウォッチの話")
        for rig in [mic, watch] {
            let done = await rig.collector.waitUntil { events in
                events.contains { if case .utterance(let u) = $0 { u.layer == .L2 } else { false } }
            }
            XCTAssertTrue(done)
            await rig.pipeline.stop()
            await rig.pipeline.settled()
        }

        let micText = try mic.records().compactMap { if case .revision(let r) = $0 { r.text } else { nil } }
        let watchText = try watch.records().compactMap { if case .revision(let r) = $0 { r.text } else { nil } }
        XCTAssertEqual(micText, ["マイクの話。"])
        XCTAssertEqual(watchText, ["ウォッチの話。"])
        let requestCount = await model.requests.count
        XCTAssertEqual(requestCount, 2, "modelへの要求は1本の待ち行列を通る")
        XCTAssertEqual(try watch.text("live.txt"), "ウォッチの話\n", "livePlatformは収録の端末のplatform")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: watch.captureDirectory.appendingPathComponent("watch.pcm").path))
    }

    func testDirectionsAreAttachedToTheUtteranceAndAppendedToTheRawAudioMeta() async throws {
        let direction = Direction(azimuthDeg: 90, confidence: 0.8)
        let rig = try await makeRig(
            fusion: FusionService(model: { nil }),
            direction: { start, end in start == 1_000_000 && end == 1_001_000 ? direction : nil })

        let first = await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
        await rig.pipeline.noteDirection(sample: first ?? 0, endSample: (first ?? 0) + 16_000, direction: direction)
        await rig.speech.emit("右から", 0, 1_000, final: true)
        await rig.dictation.emit("右から", 0, 1_000, final: true)
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        let segment = try rig.records().compactMap { if case .segment(let s) = $0 { s } else { nil } }.first
        XCTAssertEqual(segment?.direction, direction)
        let meta = try MetaTailReader(url: rig.captureDirectory.appendingPathComponent("mic.meta.jsonl")).readNew()
        XCTAssertTrue(meta.contains(.direction(sample: 0, endSample: 16_000, direction: direction)))
    }

    func testAFailureToWriteRawAudioIsReportedOnceAsAnErrorAndNothingIsFedToTheRecognizer() async throws {
        let rig = try await makeRig(fusion: FusionService(model: { nil }))
        // 満杯のディスクの代わりに、書き込みの直前で失敗させる
        await rig.pipeline.setWriteFault { throw CocoaError(.fileWriteOutOfSpace) }

        let first = await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
        let second = await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_001_000)
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        XCTAssertNil(first)
        XCTAssertNil(second)
        let fed = await rig.speech.fedFrames
        XCTAssertEqual(fed, 0)
        let errors = await rig.collector.events.compactMap { if case .error(let f) = $0 { f.message } else { nil } }
        XCTAssertEqual(errors.count, 1, "失敗が続いても、始まった時に1度だけ: \(errors)")
        XCTAssertTrue(errors.first?.contains("生音声を書けません") ?? false)
    }

    func testTheLogNeverCarriesTheUtteranceText() async throws {
        let rig = try await makeRig(fusion: FusionService(model: { nil }))

        // 音声を流す前に確定が届くと、時刻の基準点が無く発話を出せない
        await rig.speech.emit("秘密の話", 0, 1_000, final: true)
        await rig.dictation.emit("秘密の話", 0, 1_000, final: true)
        let reported = await rig.collector.waitUntil { events in
            events.contains { if case .log(let t) = $0 { t.contains("時刻の基準点") } else { false } }
        }
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        XCTAssertTrue(reported)
        let logs = await rig.collector.logs
        XCTAssertFalse(logs.contains { $0.contains("秘密の話") }, "\(logs)")
        XCTAssertTrue(logs.contains { $0.contains("4文字") })
    }

    func testAnInputDeviceChangeIsRecordedFromTheNextAudio() async throws {
        let rig = try await makeRig(fusion: FusionService(model: { nil }))
        await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
        let headset = InputDevice(name: "ヘッドセット", uid: "headset", spatial: false)

        await rig.pipeline.noteInput(headset)
        await rig.pipeline.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_001_000)
        await rig.speech.emit("あとの話", 1_000, 2_000, final: true)
        await rig.dictation.emit("あとの話", 1_000, 2_000, final: true)
        await rig.pipeline.stop()
        await rig.pipeline.settled()

        let segment = try rig.records().compactMap { if case .segment(let s) = $0 { s } else { nil } }.first
        XCTAssertEqual(segment?.input, headset)
    }

    func testASampleRateOtherThan16kIsRejectedBecauseTimesAreDerivedFromSampleNumbers() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let transcriber = DualLiveRecognizer(
            speech: ScriptedRecognizer(format: format), dictation: nil, inputFormat: format)

        XCTAssertThrowsError(
            try SourceLane(
                configuration: .init(captureDirectory: root, inputDevice: input), transcriber: transcriber)
        ) { error in
            XCTAssertEqual(error as? SourceLaneError, .unsupportedSampleRate(48_000))
        }
    }

    func testTheFusionServiceStartsFusingOnceTheModelBecomesAvailable() async throws {
        let model = fusing(to: "こんにちは。")
        let box = ModelBox()
        let shared = FusionService(model: { box.model })
        let available = await shared.modelAvailable()
        XCTAssertFalse(available)

        box.model = model

        let nowAvailable = await shared.modelAvailable()
        XCTAssertTrue(nowAvailable)
    }

    private final class ModelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: FusionModel?
        var model: FusionModel? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
