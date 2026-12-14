import AVFoundation
import NotetakeCore
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// Watchの小片（fixtureの`.m4a`。afconvertでeval fixtureのwavから作った3つ）を、`WatchRelay`の受け口にあたる
/// `WatchRecordingIngest`へ直接渡し、iPhoneの1つの収録（生音声・`timed.jsonl`・`final.md`）ができるところまでを見る。
/// 認識は偽（`ScriptedRecognizer`）。Speechが使えないiOSシミュレーターでも走る
final class WatchRecordingIngestTests: XCTestCase {
    private let session = "1796970645000"
    /// Watchの収録の開始（epoch ms）。fixtureの小片はそれぞれ約2.3秒
    private let startMS: Int64 = 1_796_970_645_000
    private let prefix = "2026-12-11_153045-watch"

    private var root: URL!
    private var stateURL: URL { root.appendingPathComponent("watch-recordings.json") }
    private var documents: URL { root.appendingPathComponent("Documents", isDirectory: true) }
    private func captureDirectory(_ prefix: String) -> URL {
        root.appendingPathComponent("capture/\(prefix)", isDirectory: true)
    }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("watch-ingest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - rig

    private actor Outcomes {
        private(set) var byToken: [String: WatchChunkOutcome] = [:]
        func record(_ token: String, _ outcome: WatchChunkOutcome) { byToken[token] = outcome }
    }

    private actor Closings {
        private(set) var items: [(prefix: String, hadPipeline: Bool, reason: WatchRecordingCloseReason)] = []
        func record(_ prefix: String, _ pipeline: LiveRecordingSession?, _ reason: WatchRecordingCloseReason) {
            items.append((prefix, pipeline != nil, reason))
        }
    }

    /// 開いたpipelineの偽の認識を、テストが後から鳴らせるように持つ
    private actor Recognizers {
        private(set) var speech: [ScriptedRecognizer] = []
        private(set) var dictation: [ScriptedRecognizer] = []
        private(set) var pipelines: [LiveRecordingSession] = []
        var openCount = 0
        func add(_ pipeline: LiveRecordingSession, speech: ScriptedRecognizer, dictation: ScriptedRecognizer) {
            pipelines.append(pipeline)
            self.speech.append(speech)
            self.dictation.append(dictation)
            openCount += 1
        }
    }

    /// 受け取り箱に未処理の小片が残っているか、の偽
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    }

    /// 生音声の書き込みを、数えて失敗させる偽（`LiveRecordingSession.setWriteFault`へ渡す）
    private final class WriteFault: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        private var failAt: Int?
        func arm(failingOnCall call: Int) { lock.withLock { calls = 0; failAt = call } }
        func disarm() { lock.withLock { failAt = nil } }
        func check() throws {
            try lock.withLock {
                calls += 1
                if calls == failAt { throw CocoaError(.fileWriteOutOfSpace) }
            }
        }
    }

    private actor LateAppends {
        private(set) var prefixes: [String] = []
        func record(_ prefix: String) { prefixes.append(prefix) }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int64
        init(_ value: Int64) { self.value = value }
        var now: Int64 { lock.withLock { value } }
        func set(_ newValue: Int64) { lock.withLock { value = newValue } }
    }

    private struct Rig {
        let ingest: WatchRecordingIngest
        let outcomes: Outcomes
        let closings: Closings
        let recognizers: Recognizers
        let clock: Clock
        let logs: LogBox
        let pending: Flag
        let fault: WriteFault
        let late: LateAppends
    }

    private final class LogBox: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        var all: [String] { lock.withLock { lines } }
    }

    private func makeRig(
        fusion: FusionService = FusionService(model: { nil }), clock: Clock? = nil,
        failOpen: (@Sendable () -> Bool)? = nil, pending: Flag = Flag(), fault: WriteFault = WriteFault()
    ) -> Rig {
        let late = LateAppends()
        let outcomes = Outcomes()
        let closings = Closings()
        let recognizers = Recognizers()
        let clock = clock ?? Clock(startMS + 60_000)
        let logs = LogBox()
        let documents = documents
        let root: URL = self.root
        struct OpenFailure: Error {}
        let configuration = WatchRecordingIngest.Configuration(
            stateURL: stateURL, timeZone: TimeZone(identifier: "Asia/Tokyo")!,
            captureDirectory: { root.appendingPathComponent("capture/\($0)", isDirectory: true) },
            hasPendingChunks: { _ in pending.isSet },
            lateChunkAppended: { await late.record($0) },
            prefixTaken: { FileManager.default.fileExists(atPath: root.appendingPathComponent("capture/\($0)").path) },
            openLive: { prefix, chunk in
                if failOpen?() == true { throw OpenFailure() }
                let speech = ScriptedRecognizer()
                let dictation = ScriptedRecognizer()
                let transcriber = DualLiveRecognizer(
                    speech: speech, dictation: dictation, inputFormat: ScriptedRecognizer.format, tickMS: 10,
                    nowMS: { 0 })
                let pipeline = try makeSingleLaneSession(
                    prefix: prefix, outputDirectory: documents,
                    captureDirectory: root.appendingPathComponent("capture/\(prefix)", isDirectory: true),
                    source: .watch, platform: .watchos, deviceID: chunk.device, deviceName: chunk.deviceName,
                    owner: chunk.owner, priority: .watch,
                    input: InputDevice(name: "Apple Watch", uid: chunk.device, spatial: false),
                    transcriber: transcriber, fusion: fusion)
                try await pipeline.begin()
                await pipeline.setWriteFault { try fault.check() }
                await recognizers.add(pipeline, speech: speech, dictation: dictation)
                return pipeline
            },
            closed: { prefix, pipeline, reason in await closings.record(prefix, pipeline, reason) },
            report: { token, outcome in Task { await outcomes.record(token, outcome) } },
            log: { logs.add($0) },
            nowMS: { clock.now })
        return Rig(
            ingest: WatchRecordingIngest(configuration: configuration), outcomes: outcomes, closings: closings,
            recognizers: recognizers, clock: clock, logs: logs, pending: pending, fault: fault, late: late)
    }

    private func fixtureURL(_ index: Int) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleToken.self)
        #endif
        return try XCTUnwrap(
            bundle.url(forResource: "watch-chunk-\(index)", withExtension: "m4a", subdirectory: "Fixtures/watch"))
    }

    /// 受け取り箱は処理が済むまで音声を消さないので、テストでもfixtureをそのまま渡す
    private func input(_ index: Int, startAtMS: Int64, token: String? = nil, receivedAtMS: Int64? = nil) throws
        -> WatchChunkInput
    {
        let metadata = WatchChunkMetadata(
            session: session, index: index, startAtMS: startAtMS, sampleRate: 48_000, device: "watch-abc",
            deviceName: "テストのApple Watch", owner: "私", durationMS: 2_297)
        return WatchChunkInput(
            token: token ?? "t\(index)", chunk: metadata, audioURL: try fixtureURL(index),
            receivedAtMS: receivedAtMS ?? startAtMS + 3_000)
    }

    private func sampleCount(_ index: Int) throws -> Int {
        try WatchChunkAudio.samples(from: fixtureURL(index)).count
    }

    private func pcm(_ prefix: String) throws -> [Float] {
        CapturePCM.decode(try Data(contentsOf: captureDirectory(prefix).appendingPathComponent("watch.pcm")))
    }

    private func records(_ prefix: String) throws -> [Record] {
        let url = documents.appendingPathComponent("\(prefix).timed.jsonl")
        return SessionTranscript.records(timedText: try String(contentsOf: url, encoding: .utf8))
    }

    private func waitForOutcomes(_ rig: Rig, _ tokens: [String]) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let have = await rig.outcomes.byToken
            if tokens.allSatisfy({ have[$0] != nil }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    // MARK: - 小片の変換

    func testAChunkDecodesTo16kHzMonoWhateverTheCodecRate() throws {
        // 48kHzで符号化した小片も16kHzで符号化した小片も、約2.3秒ぶんの16kHzのsampleになる
        for index in 0...2 {
            let count = try sampleCount(index)
            XCTAssertEqual(Double(count), 2.297 * 16_000, accuracy: 2_048, "chunk \(index): \(count)")
        }
    }

    // MARK: - 生音声と時刻

    func testChunksAreAppendedToTheWatchRawAudioAndTheGapBetweenThemStaysAGap() async throws {
        let rig = makeRig()
        let gapStartMS = startMS + 10_000  // 小片1は小片0の終わりから約7.7秒あとに始まる
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(1, startAtMS: gapStartMS))

        let first = try sampleCount(0)
        let second = try sampleCount(1)
        let samples = try pcm(prefix)
        XCTAssertEqual(samples.count, first + second)
        let meta = try MetaTailReader(url: captureDirectory(prefix).appendingPathComponent("watch.meta.jsonl")).readNew()
        XCTAssertEqual(meta.first, .anchor(CaptureAnchor(sample: 0, ms: startMS)))
        XCTAssertTrue(
            meta.contains(.anchor(CaptureAnchor(sample: Int64(first), ms: gapStartMS))),
            "隙間は、次の小片の開始時刻のanchorとして残る: \(meta)")

        // 隙間をまたいだ2つの発話は、それぞれの小片の壁時計に置かれる（隙間は詰められない）
        let speech = await rig.recognizers.speech[0]
        let dictation = await rig.recognizers.dictation[0]
        await speech.emit("前の話", 0, 1_000, final: true)
        await dictation.emit("前の話", 0, 1_000, final: true)
        // 小片1の先頭のsampleを丸めて手前へ落とさないよう、切り上げる
        let secondStartMS = (Int64(first) + 15) / 16
        await speech.emit("後の話", secondStartMS, secondStartMS + 1_000, final: true)
        await dictation.emit("後の話", secondStartMS, secondStartMS + 1_000, final: true)
        let pipeline = await rig.recognizers.pipelines[0]
        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 1, device: "watch-abc"))
        await pipeline.settled()

        let segments = try records(prefix).compactMap { if case .segment(let s) = $0 { s } else { nil } }
        XCTAssertEqual(segments.map(\.text), ["前の話", "後の話"])
        XCTAssertEqual(segments[0].start, startMS)
        XCTAssertEqual(segments[1].start, gapStartMS, accuracy: 2, "ms単位の丸めだけ許す")
    }

    func testTheRecordingIsSavedAsAWatchRecordingOfTheIPhone() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))

        let info = try XCTUnwrap(
            JSONFile.read(
                CaptureSessionInfo.self,
                from: CaptureSessionPaths.sessionInfoURL(sessionDirectory: captureDirectory(prefix))))
        XCTAssertEqual(info.platform, .watchos)
        XCTAssertEqual(info.device, "watch-abc")
        XCTAssertEqual(info.deviceName, "テストのApple Watch")
        XCTAssertEqual(info.owner, "私")

        let speech = await rig.recognizers.speech[0]
        let dictation = await rig.recognizers.dictation[0]
        await speech.emit("ウォッチの話", 0, 1_000, final: true)
        await dictation.emit("ウォッチの話", 0, 1_000, final: true)
        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 0, device: "watch-abc"))
        let pipeline = await rig.recognizers.pipelines[0]
        await pipeline.settled()

        let segment = try XCTUnwrap(records(prefix).compactMap { if case .segment(let s) = $0 { s } else { nil } }.first)
        XCTAssertEqual(segment.platform, .watchos)
        XCTAssertEqual(segment.source, .watch)
        XCTAssertEqual(segment.session, prefix)
        let live = try String(contentsOf: documents.appendingPathComponent("\(prefix).live.txt"), encoding: .utf8)
        XCTAssertEqual(live, "ウォッチの話\n")
    }

    // MARK: - 順序と重複

    func testChunksArrivingOutOfOrderAreAppendedInIndexOrder() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(2, startAtMS: startMS + 4_600))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300))

        var expected: [Float] = []
        for index in 0...2 { expected += try WatchChunkAudio.samples(from: fixtureURL(index)) }
        XCTAssertEqual(try pcm(prefix).count, expected.count)
        // 小片2は、小片1が届くまで足されない（保留）。足された順は、番号順
        let state = await rig.ingest.ingested(session: session)
        XCTAssertEqual(state?.assembly.orderedIndexes, [0, 1, 2])
        let ok = await waitForOutcomes(rig, ["t0", "t1", "t2"])
        XCTAssertTrue(ok)
        let outcomes = await rig.outcomes.byToken
        XCTAssertEqual(Set(outcomes.values), [.processed])
    }

    func testAHeldChunkIsNotReportedAsProcessedUntilItsTurn() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(2, startAtMS: startMS + 4_600))

        _ = await waitForOutcomes(rig, ["t0"])
        let outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["t0"], .processed)
        XCTAssertNil(outcomes["t2"], "番号が飛んでいる間は、受け取り箱に残る")
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0))
    }

    func testADuplicateChunkIsAppendedOnce() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300, token: "again"))

        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
        _ = await waitForOutcomes(rig, ["again"])
        let outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["again"], .discarded("重複"))
    }

    // MARK: - 収録の終わり

    func testTheRecordingClosesWhenTheEndMarkAndEveryChunkAreIn() async throws {
        let rig = makeRig()
        // 印が小片より先に届く
        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 2, device: "watch-abc"))
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300))
        var closings = await rig.closings.items
        XCTAssertTrue(closings.isEmpty, "2番までそろうまでは閉じない")
        let mid = await rig.ingest.ingested(session: session)
        XCTAssertFalse(mid?.isClosed ?? true)

        await rig.ingest.ingest(try input(2, startAtMS: startMS + 4_600))

        closings = await rig.closings.items
        XCTAssertEqual(closings.count, 1)
        XCTAssertEqual(closings.first?.prefix, prefix)
        XCTAssertEqual(closings.first?.reason, .complete)
        XCTAssertEqual(closings.first?.hadPipeline, true)
        let state = await rig.ingest.ingested(session: session)
        XCTAssertTrue(state?.isClosed ?? false)
        // ライブの収録は閉じている（session_endとfinal.md）。L3はこの収録の生音声全体に対して、閉じた側が始める
        if case .sessionEnd = try records(prefix).last {} else { XCTFail("session_endが最後に無い") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: documents.appendingPathComponent("\(prefix).final.md").path))
        let open = await rig.ingest.openPrefixes()
        XCTAssertTrue(open.isEmpty)
    }

    func testWithoutAnEndMarkItClosesThirtyMinutesAfterTheLastChunkWithWhatArrived() async throws {
        let clock = Clock(startMS + 60_000)
        let rig = makeRig(clock: clock)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: clock.now))
        // 小片1は来ない。小片2は番号が飛んでいるので保留される
        await rig.ingest.ingest(try input(2, startAtMS: startMS + 4_600, receivedAtMS: clock.now))

        // 小片2は番号が飛んでいるので、2分待っても小片1が来なければ飛ばして足される（この時刻が最後の小片の処理）
        clock.set(startMS + 60_000 + WatchRecordingAssembly.timeoutMS - 1)
        await rig.ingest.tick()
        var closings = await rig.closings.items
        XCTAssertTrue(closings.isEmpty)
        let open = await rig.ingest.openPrefixes()
        XCTAssertEqual(open, [prefix])

        clock.set(clock.now + WatchRecordingAssembly.timeoutMS)
        await rig.ingest.tick()

        closings = await rig.closings.items
        XCTAssertEqual(closings.map(\.reason), [.timedOut])
        // そろっている分（0と、保留していた2）だけで閉じる
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(2))
        let state = await rig.ingest.ingested(session: session)
        XCTAssertEqual(state?.assembly.missingIndexes, [1])
        if case .sessionEnd = try records(prefix).last {} else { XCTFail("session_endが最後に無い") }
    }

    func testAChunkThatArrivesAfterTheRecordingClosedIsAppendedToItsRawAudioAndTheRecordingIsFinalizedAgain() async throws {
        let clock = Clock(startMS + 60_000)
        let rig = makeRig(clock: clock)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: clock.now))
        clock.set(startMS + 60_000 + WatchRecordingAssembly.timeoutMS)
        await rig.ingest.tick()

        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300, token: "late"))

        _ = await waitForOutcomes(rig, ["late"])
        let outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["late"], .processed)
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
        let appended = await rig.late.prefixes
        XCTAssertEqual(appended, [prefix], "その収録の確定し直しを頼む")
        let state = await rig.ingest.ingested(session: session)
        XCTAssertEqual(state?.assembly.orderedIndexes, [0, 1])
        XCTAssertTrue(state?.isClosed ?? false)
        XCTAssertFalse(rig.logs.all.isEmpty)

        // 同じ小片がもう一度届いても、足さない
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300, token: "dup"))
        _ = await waitForOutcomes(rig, ["dup"])
        let again = await rig.outcomes.byToken
        XCTAssertEqual(again["dup"], .discarded("重複"))
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
    }

    func testAChunkThatArrivesAfterTheRawAudioWasDeletedStartsANewWatchRecording() async throws {
        let clock = Clock(startMS + 60_000)
        let rig = makeRig(clock: clock)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: clock.now))
        clock.set(startMS + 60_000 + WatchRecordingAssembly.timeoutMS)
        await rig.ingest.tick()
        // 7日の削除で、生音声が既に無い
        try FileManager.default.removeItem(at: captureDirectory(prefix))

        let lateStartMS = startMS + 2_300
        await rig.ingest.ingest(try input(1, startAtMS: lateStartMS, token: "late"))

        _ = await waitForOutcomes(rig, ["late"])
        let outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["late"], .processed)
        let appended = await rig.late.prefixes
        XCTAssertTrue(appended.isEmpty, "確定し直す生音声が無い")
        let newPrefix = "2026-12-11_153047-watch"
        XCTAssertEqual(try pcm(newPrefix).count, try sampleCount(1))
        let opened = await rig.recognizers.openCount
        XCTAssertEqual(opened, 2, "新しい収録のライブ処理を開く")
        let open = await rig.ingest.openPrefixes()
        XCTAssertEqual(open, [newPrefix])
        XCTAssertTrue(rig.logs.all.contains { $0.contains("新しいWatchの収録として保存") }, "\(rig.logs.all)")
    }

    // MARK: - 30分の起点と、処理待ちの小片

    func testChunksReceivedLongAgoAndProcessedNowDoNotCloseTheRecordingEarly() async throws {
        let clock = Clock(startMS + 3 * 3_600_000)  // 受け取ってから3時間後に処理する
        let rig = makeRig(clock: clock)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: startMS + 3_000))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300, receivedAtMS: startMS + 5_000))
        await rig.ingest.tick()

        var closings = await rig.closings.items
        XCTAssertTrue(closings.isEmpty, "30分の起点は、最後に小片を処理した時刻")
        let open = await rig.ingest.openPrefixes()
        XCTAssertEqual(open, [prefix])

        clock.set(clock.now + WatchRecordingAssembly.timeoutMS)
        await rig.ingest.tick()
        closings = await rig.closings.items
        XCTAssertEqual(closings.map(\.reason), [.timedOut])
    }

    func testItDoesNotCloseWhileChunksOfTheRecordingAreStillWaitingInTheInbox() async throws {
        let clock = Clock(startMS + 60_000)
        let pending = Flag()
        let rig = makeRig(clock: clock, pending: pending)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: clock.now))
        // 終わりの印が先に届き、小片1はライブ処理を始められず受け取り箱に残っている
        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 1, device: "watch-abc"))
        pending.set(true)

        clock.set(startMS + 60_000 + 2 * WatchRecordingAssembly.timeoutMS)
        await rig.ingest.tick()
        var closings = await rig.closings.items
        XCTAssertTrue(closings.isEmpty, "受け取り箱に残る小片がある間は閉じない")

        pending.set(false)
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300, receivedAtMS: startMS + 5_000))
        closings = await rig.closings.items
        XCTAssertEqual(closings.map(\.reason), [.complete], "残っていた小片を処理して、そろって閉じる")
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
    }

    // MARK: - 小片の途中の失敗

    func testAChunkThatFailsHalfWayIsNotAppendedTwiceWhenItIsProcessedAgain() async throws {
        let fault = WriteFault()
        let rig = makeRig(fault: fault)
        // 小片は3つに分かれて書かれる（1秒ずつ）。2つ目で失敗させる
        fault.arm(failingOnCall: 2)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "first"))

        _ = await waitForOutcomes(rig, ["first"])
        var outcomes = await rig.outcomes.byToken
        guard case .failed = outcomes["first"] else { return XCTFail("\(String(describing: outcomes["first"]))") }
        XCTAssertEqual(try pcm(prefix).count, 0, "途中まで書いた分は、小片の先頭へ戻す")

        fault.disarm()
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "retry"))

        _ = await waitForOutcomes(rig, ["retry"])
        outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["retry"], .processed)
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0), "再処理しても、1回分だけ")
        let meta = try MetaTailReader(url: captureDirectory(prefix).appendingPathComponent("watch.meta.jsonl")).readNew()
        XCTAssertEqual(meta.filter { if case .anchor = $0 { true } else { false } }.count, 1)
        // ライブの層へは、書き直した範囲を二度渡さない
        let speech = await rig.recognizers.speech[0]
        let fed = await speech.fedFrames
        XCTAssertEqual(fed, try sampleCount(0))
    }

    func testHalfWrittenAudioLeftByAProcessThatDiedIsDroppedBeforeTheNextChunk() async throws {
        let first = makeRig()
        await first.ingest.ingest(try input(0, startAtMS: startMS))
        let pipeline = await first.recognizers.pipelines[0]
        await pipeline.abort()
        // 小片1の途中まで書いて、processが落ちた（足し終えた記録が無い）状況
        let pcmURL = captureDirectory(prefix).appendingPathComponent("watch.pcm")
        let handle = try FileHandle(forWritingTo: pcmURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: CapturePCM.encode([Float](repeating: 0.3, count: 5_000)))
        try handle.close()

        let second = makeRig()
        await second.ingest.ingest(try input(1, startAtMS: startMS + 2_300))

        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
    }

    func testHalfWrittenAudioOfTheVeryFirstChunkIsDroppedAndTheInputDeviceIsWrittenAgain() async throws {
        let fault = WriteFault()
        let first = makeRig(fault: fault)
        // 最初の小片の途中（足し終えた記録が無い）で処理が落ちた状況: 1秒目は書けて2秒目で失敗し、
        // その後に別の書きかけが残ったままprocessが落ちたものとする
        fault.arm(failingOnCall: 2)
        await first.ingest.ingest(try input(0, startAtMS: startMS, token: "first"))
        let pipeline = await first.recognizers.pipelines[0]
        await pipeline.abort()
        let pcmURL = captureDirectory(prefix).appendingPathComponent("watch.pcm")
        let handle = try FileHandle(forWritingTo: pcmURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: CapturePCM.encode([Float](repeating: 0.3, count: 5_000)))
        try handle.close()

        let second = makeRig()
        await second.ingest.ingest(try input(0, startAtMS: startMS, token: "again"))

        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0), "最初の小片の書きかけも、先頭へ戻してから書く")
        let meta = try MetaTailReader(url: captureDirectory(prefix).appendingPathComponent("watch.meta.jsonl")).readNew()
        XCTAssertEqual(meta.filter { if case .device = $0 { true } else { false } }.count, 1, "戻した後も入力機器の行がある")
    }

    // MARK: - logの間引き

    func testTheRetryLogIsWrittenOnceAndOnTheRecoveryOnly() async throws {
        let failing = Clock(1)
        let rig = makeRig(failOpen: { failing.now == 1 })
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "a"))
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "b"))
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "c"))
        XCTAssertEqual(rig.logs.all.filter { $0.contains("始められません") }.count, 1, "\(rig.logs.all)")

        failing.set(2)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "d"))
        XCTAssertEqual(rig.logs.all.filter { $0.contains("始められました") }.count, 1, "\(rig.logs.all)")
        XCTAssertEqual(rig.logs.all.filter { $0.contains("始められません") }.count, 1)
    }

    // MARK: - 永続形式

    func testARecordingBookWrittenBeforeTheRenameStillLoads() async throws {
        // `WatchRecordingState`の時に書かれた形（keyはプロパティ名）。型名を変えても、端末に残った状態を読めること
        let legacy = """
            {"1700000000000": {"session": "1700000000000", "prefix": "20231115-071320", "device": "watch-1",
             "deviceName": "Apple Watch", "owner": "私",
             "assembly": {"received": [0, 1], "lastIndex": 1, "lastChunkAtMS": 1700000002300},
             "rawCommit": {"samples": 32000, "metaBytes": 120}, "closedAtMS": 1700000003000, "closeReason": "complete"}}
            """
        try legacy.write(to: stateURL, atomically: true, encoding: .utf8)

        let rig = makeRig()
        let recording = await rig.ingest.ingested(session: "1700000000000")

        XCTAssertEqual(recording?.prefix, "20231115-071320")
        XCTAssertEqual(recording?.device, "watch-1")
        XCTAssertEqual(recording?.owner, "私")
        XCTAssertEqual(recording?.assembly.orderedIndexes, [0, 1])
        XCTAssertEqual(recording?.rawCommit, RawAudioCheckpoint(samples: 32000, metaBytes: 120))
        XCTAssertEqual(recording?.closedAtMS, 1_700_000_003_000)
        XCTAssertEqual(recording?.closeReason, .complete)
        XCTAssertEqual(recording?.isClosed, true)
    }

    func testTheRecordingBookIsWrittenWithTheSameKeysAsBefore() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))

        let data = try Data(contentsOf: stateURL)
        let book = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
        let entry = try XCTUnwrap(book[session])
        let keys = Set(entry.keys)

        XCTAssertTrue(
            keys.isSuperset(of: ["session", "prefix", "device", "deviceName", "owner", "assembly", "rawCommit"]), "\(keys)")
        XCTAssertTrue(keys.isSubset(of: ["session", "prefix", "device", "deviceName", "owner", "assembly", "rawCommit", "closedAtMS", "closeReason"]), "\(keys)")
    }

    // MARK: - 再起動

    func testARecordingThatSurvivesARestartKeepsItsPrefixAndAppendsToTheSameRawAudio() async throws {
        let first = makeRig()
        await first.ingest.ingest(try input(0, startAtMS: startMS))
        let pipeline = await first.recognizers.pipelines[0]
        await pipeline.abort()

        let second = makeRig()
        let open = await second.ingest.openPrefixes()
        XCTAssertEqual(open, [prefix], "起動時の回復が、収録の続きを確定の対象から外せる")
        await second.ingest.ingest(try input(1, startAtMS: startMS + 2_300))

        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0) + sampleCount(1))
        let state = await second.ingest.ingested(session: session)
        XCTAssertEqual(state?.prefix, prefix)
        XCTAssertEqual(state?.assembly.orderedIndexes, [0, 1])
        let opened = await second.recognizers.openCount
        XCTAssertEqual(opened, 1, "再起動後は、同じprefixでライブ処理を開き直す")
    }

    func testARestartedRecordingThatTimedOutClosesWithoutALivePipeline() async throws {
        let clock = Clock(startMS + 60_000)
        let first = makeRig(clock: clock)
        await first.ingest.ingest(try input(0, startAtMS: startMS, receivedAtMS: clock.now))
        let pipeline = await first.recognizers.pipelines[0]
        await pipeline.abort()

        clock.set(startMS + 60_000 + WatchRecordingAssembly.timeoutMS)
        let second = makeRig(clock: clock)
        await second.ingest.tick()

        let closings = await second.closings.items
        XCTAssertEqual(closings.count, 1)
        XCTAssertEqual(closings.first?.hadPipeline, false)
        XCTAssertEqual(closings.first?.reason, .timedOut)
    }

    // MARK: - 環境の事情

    func testWhenTheLiveLayersCannotStartTheChunkIsLeftToBeRetried() async throws {
        let failing = Clock(1)
        let rig = makeRig(failOpen: { failing.now == 1 })
        await rig.ingest.ingest(try input(0, startAtMS: startMS))

        _ = await waitForOutcomes(rig, ["t0"])
        var outcomes = await rig.outcomes.byToken
        guard case .retryLater = outcomes["t0"] else { return XCTFail("\(String(describing: outcomes["t0"]))") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: captureDirectory(prefix).appendingPathComponent("watch.pcm").path))

        failing.set(2)
        await rig.ingest.ingest(try input(0, startAtMS: startMS, token: "retry"))

        _ = await waitForOutcomes(rig, ["retry"])
        outcomes = await rig.outcomes.byToken
        XCTAssertEqual(outcomes["retry"], .processed)
        XCTAssertEqual(try pcm(prefix).count, try sampleCount(0))
    }

    func testTheLogNeverCarriesTheUtteranceText() async throws {
        let rig = makeRig()
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        let speech = await rig.recognizers.speech[0]
        let dictation = await rig.recognizers.dictation[0]
        await speech.emit("秘密の話", 0, 1_000, final: true)
        await dictation.emit("秘密の話", 0, 1_000, final: true)
        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 0, device: "watch-abc"))
        let pipeline = await rig.recognizers.pipelines[0]
        await pipeline.settled()

        XCTAssertFalse(rig.logs.all.contains { $0.contains("秘密の話") }, "\(rig.logs.all)")
    }

    // MARK: - micとの同時収録

    func testTheMicAndWatchRecordingsRunAtTheSameTimeAndBothWriteTheirTimedRecords() async throws {
        let model = FakeFusionModel { request in FusionReply(text: request.primary.text + "。", basis: .speech) }
        let shared = FusionService(model: { model })
        let rig = makeRig(fusion: shared)

        // mic側のpipelineを、Watchの小片を処理している間も動かし続ける
        let micPrefix = "2026-12-11_153045-iphone"
        let micSpeech = ScriptedRecognizer()
        let micDictation = ScriptedRecognizer()
        let micPipeline = try makeSingleLaneSession(
            prefix: micPrefix, outputDirectory: documents, captureDirectory: captureDirectory(micPrefix),
            deviceName: "iPhone", input: InputDevice(name: "iPhoneのマイク", uid: "iphone-mic", spatial: false),
            transcriber: DualLiveRecognizer(
                speech: micSpeech, dictation: micDictation, inputFormat: ScriptedRecognizer.format, tickMS: 10,
                nowMS: { 0 }),
            fusion: shared)
        try await micPipeline.begin()

        let micFeeding = Task {
            for second in 0..<4 {
                await micPipeline.feed(
                    samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 2_000_000 + Int64(second) * 1_000)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        await rig.ingest.ingest(try input(0, startAtMS: startMS))
        await rig.ingest.ingest(try input(1, startAtMS: startMS + 2_300))
        await micFeeding.value

        await micSpeech.emit("マイクの話", 0, 1_000, final: true)
        await micDictation.emit("マイクの話", 0, 1_000, final: true)
        let watchSpeech = await rig.recognizers.speech[0]
        let watchDictation = await rig.recognizers.dictation[0]
        await watchSpeech.emit("ウォッチの話", 0, 1_000, final: true)
        await watchDictation.emit("ウォッチの話", 0, 1_000, final: true)
        await model.waitForCalls(2)

        await rig.ingest.receive(end: WatchRecordingEnd(session: session, lastIndex: 1, device: "watch-abc"))
        await micPipeline.stop()
        await micPipeline.settled()
        let watchPipeline = await rig.recognizers.pipelines[0]
        await watchPipeline.settled()

        let micSegments = try records(micPrefix).compactMap { if case .segment(let s) = $0 { s } else { nil } }
        let watchSegments = try records(prefix).compactMap { if case .segment(let s) = $0 { s } else { nil } }
        XCTAssertEqual(micSegments.map(\.text), ["マイクの話"])
        XCTAssertEqual(micSegments.first?.source, .mic)
        XCTAssertEqual(watchSegments.map(\.text), ["ウォッチの話"])
        XCTAssertEqual(watchSegments.first?.source, .watch)
        XCTAssertTrue(FileManager.default.fileExists(atPath: captureDirectory(micPrefix).appendingPathComponent("mic.pcm").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: captureDirectory(prefix).appendingPathComponent("watch.pcm").path))
        let requestCount = await model.requests.count
        XCTAssertEqual(requestCount, 2, "合成は端末で1本の待ち行列を通る")
    }
}
