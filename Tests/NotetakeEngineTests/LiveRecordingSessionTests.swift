import NotetakeCore
import XCTest

@testable import NotetakeEngine

/// 1収録に複数のsourceのlaneを置く組み立てと、閉じる途中の収録の扱い。偽の認識で回すので、Speechが使えないiOSシミュレーターでも走る
final class LiveRecordingSessionTests: XCTestCase {
    private actor EventLog {
        private(set) var events: [LiveRecordingEvent] = []

        func run(_ stream: AsyncStream<LiveRecordingEvent>) async {
            for await event in stream { events.append(event) }
        }

        func waitUntil(timeout: TimeInterval = 5, _ predicate: @Sendable ([LiveRecordingEvent]) -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if predicate(events) { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return predicate(events)
        }

        var errors: [LiveFailure] { events.compactMap { if case .error(let f) = $0 { f } else { nil } } }
        var recovered: [LiveOperation] { events.compactMap { if case .recovered(let o) = $0 { o } else { nil } } }
    }

    private struct LaneRig {
        let source: Source
        let speech: ScriptedRecognizer
        let dictation: ScriptedRecognizer
        let lane: SourceLane
    }

    private struct Rig {
        let session: LiveRecordingSession
        let lanes: [Source: LaneRig]
        let log: EventLog
        let documents: URL
        let prefix: String

        func records() throws -> [Record] {
            let text = try String(contentsOf: documents.appendingPathComponent("\(prefix).timed.jsonl"), encoding: .utf8)
            return SessionTranscript.records(timedText: text)
        }

        var segments: [Segment] {
            get throws { try records().compactMap { if case .segment(let s) = $0 { s } else { nil } } }
        }

        var revisions: [RevisionRecord] {
            get throws { try records().compactMap { if case .revision(let r) = $0 { r } else { nil } } }
        }

        var sessionEndCount: Int {
            get throws { try records().filter { if case .sessionEnd = $0 { true } else { false } }.count }
        }
    }

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("live-session-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLane(source: Source, captureDirectory: URL) throws -> LaneRig {
        let speech = ScriptedRecognizer()
        let dictation = ScriptedRecognizer()
        let transcriber = DualLiveRecognizer(
            speech: speech, dictation: dictation, inputFormat: ScriptedRecognizer.format, tickMS: 10, nowMS: { 0 })
        let lane = try SourceLane(
            configuration: .init(
                source: source, captureDirectory: captureDirectory,
                inputDevice: source == .system
                    ? .system : InputDevice(name: "マイク", uid: "mic", spatial: false),
                owner: source == .system ? "相手側" : nil, priority: source == .mic ? .mic : .watch),
            transcriber: transcriber)
        return LaneRig(source: source, speech: speech, dictation: dictation, lane: lane)
    }

    private func makeRig(
        prefix: String, sources: [Source], fusion: FusionService, drainTimeout: Duration = .seconds(5),
        archive: SessionArchive = SessionArchive(), restoring: (reconciler: Reconciler, lastSeq: Int)? = nil,
        read: Bool = true, startedAt: Date? = nil, liveFusion: Bool = true
    ) async throws -> Rig {
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let captureDirectory = root.appendingPathComponent("capture/\(prefix)", isDirectory: true)
        try FileManager.default.createDirectory(at: captureDirectory, withIntermediateDirectories: true)
        let laneRigs = try sources.map { try makeLane(source: $0, captureDirectory: captureDirectory) }
        let session = try LiveRecordingSession(
            configuration: .init(
                prefix: prefix, outputDirectory: documents, sessionInfoDirectory: captureDirectory,
                deviceID: "dev-1", deviceName: "テスト端末", owner: "私", drainTimeout: drainTimeout,
                liveFusion: liveFusion, startedAt: startedAt),
            lanes: laneRigs.map(\.lane), archive: archive, fusion: fusion)
        if let restoring { try await session.restore(reconciler: restoring.reconciler, seq: restoring.lastSeq) }
        try await session.begin()
        let log = EventLog()
        let stream = session.events
        if read { Task { await log.run(stream) } }
        return Rig(
            session: session, lanes: Dictionary(uniqueKeysWithValues: laneRigs.map { ($0.source, $0) }), log: log,
            documents: documents, prefix: prefix)
    }

    /// そのsourceへ1秒分の音声を流し、S・Dの確定を1組出す。`index`番目の1秒の範囲
    private func speak(_ rig: Rig, _ source: Source, _ text: String, index: Int, startMS: Int64 = 1_000_000) async {
        let lane = rig.lanes[source]!
        await rig.session.feed(
            samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: startMS + Int64(index) * 1_000,
            source: source)
        await lane.speech.emit(text, Int64(index) * 1_000, Int64(index + 1) * 1_000, final: true)
        await lane.dictation.emit(text, Int64(index) * 1_000, Int64(index + 1) * 1_000, final: true)
    }

    private func appending(_ suffix: String = "。") -> FakeFusionModel {
        FakeFusionModel { FusionReply(text: $0.primary.text + suffix, basis: .speech) }
    }

    func testTwoLanesOfOneRecordingShareOneMonotonicSeqAndWriteSessionEndOnce() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { nil }))

        for index in 0..<3 {
            await speak(rig, .mic, "マイク\(index)", index: index)
            await speak(rig, .system, "システム\(index)", index: index)
        }
        let saved = await rig.log.waitUntil { events in
            events.filter { if case .utterance = $0 { true } else { false } }.count == 6
        }
        await rig.session.stop()
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(saved)
        let segments = try rig.segments
        XCTAssertEqual(segments.map(\.seq), Array(1...6), "ファイルへ書いた順に、重ならず単調に増える")
        XCTAssertEqual(Set(segments.filter { $0.source == .mic }.map(\.text)), ["マイク0", "マイク1", "マイク2"])
        XCTAssertEqual(Set(segments.filter { $0.source == .system }.map(\.text)), ["システム0", "システム1", "システム2"])
        XCTAssertEqual(segments.filter { $0.source == .system }.map(\.input), Array(repeating: .system, count: 3))
        XCTAssertEqual(try rig.sessionEndCount, 1, "laneが2本でも、停止を2回呼んでも、session_endは1回")
        let records = try rig.records()
        XCTAssertEqual(records.filter { if case .session = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(records.filter { if case .device = $0 { true } else { false } }.count, 1)
        if case .sessionEnd = records.last {} else { XCTFail("session_endが最後に無い") }
        let sessionJSON = root.appendingPathComponent("capture/\(rig.prefix)/session.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionJSON.path))
        for source in ["mic", "system"] {
            let pcm = root.appendingPathComponent("capture/\(rig.prefix)/\(source).pcm")
            XCTAssertEqual(CapturePCM.decode(try Data(contentsOf: pcm)).count, 48_000, "\(source)の生音声はlaneごとに別のファイル")
        }
    }

    func testTheFusionLedgerOfTwoLanesDoesNotMixTheirRevisions() async throws {
        let model = appending()
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { model }))

        await speak(rig, .mic, "マイクの話", index: 0)
        await speak(rig, .system, "システムの話", index: 0)
        let fused = await rig.log.waitUntil { events in
            events.filter { if case .utterance(let u) = $0 { u.layer == .L2 } else { false } }.count == 2
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(fused)
        let segments = try rig.segments
        let revisions = try rig.revisions
        XCTAssertEqual(revisions.count, 2)
        for revision in revisions {
            let segment = try XCTUnwrap(segments.first { $0.id == revision.segment })
            XCTAssertEqual(revision.text, segment.text + "。", "改訂は、同じidの発話の文から作られる")
        }
        XCTAssertEqual(Set(revisions.map(\.segment)).count, 2)
    }

    func testLateResultsOfTwoClosingRecordingsEachLandInTheirOwnRecording() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let shared = FusionService(model: { model })
        let first = try await makeRig(prefix: "2026-12-11_153045-iphone", sources: [.mic], fusion: shared)
        await speak(first, .mic, "最初の収録", index: 0)
        await model.waitForCalls(1)
        let second = try await makeRig(prefix: "2026-12-11_153100-iphone", sources: [.mic], fusion: shared)
        await speak(second, .mic, "次の収録", index: 0)
        // 2件目は、1件目がmodelの中にいる間は待ち行列で待つ
        try await Task.sleep(for: .milliseconds(100))

        // どちらも合成を待たずに閉じる（閉じる途中の収録が2つ）
        await first.session.stop()
        await second.session.stop()
        XCTAssertTrue(try first.revisions.isEmpty)
        XCTAssertTrue(try second.revisions.isEmpty)
        await model.openGate()
        await first.session.settled()
        await second.session.settled()

        XCTAssertEqual(try first.revisions.map(\.text), ["最初の収録。"])
        XCTAssertEqual(try second.revisions.map(\.text), ["次の収録。"])
        XCTAssertEqual(try first.sessionEndCount, 1)
        XCTAssertEqual(try second.sessionEndCount, 1)
        let firstFinal = try String(contentsOf: first.documents.appendingPathComponent("\(first.prefix).final.md"), encoding: .utf8)
        let secondFinal = try String(contentsOf: second.documents.appendingPathComponent("\(second.prefix).final.md"), encoding: .utf8)
        XCTAssertTrue(firstFinal.contains("最初の収録。") && !firstFinal.contains("次の収録"))
        XCTAssertTrue(secondFinal.contains("次の収録。") && !secondFinal.contains("最初の収録"))
    }

    func testARecordingThatGivesUpWaitingWithdrawsItsQueuedRequestsSoTheNextRecordingIsNotDelayed() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let shared = FusionService(model: { model })
        let holder = try await makeRig(prefix: "2026-12-11_153045-iphone", sources: [.mic], fusion: shared)
        await speak(holder, .mic, "modelの中の発話", index: 0)
        await model.waitForCalls(1)
        let closing = try await makeRig(
            prefix: "2026-12-11_153100-iphone", sources: [.mic], fusion: shared, drainTimeout: .milliseconds(100))
        await speak(closing, .mic, "締め切られる発話", index: 0)
        try await Task.sleep(for: .milliseconds(100))

        await closing.session.stop()
        await closing.session.settled()
        let next = try await makeRig(prefix: "2026-12-11_153200-iphone", sources: [.mic], fusion: shared)
        await speak(next, .mic, "次の収録の発話", index: 0)
        try await Task.sleep(for: .milliseconds(100))
        await model.openGate()
        let fused = await next.log.waitUntil { events in
            events.contains { if case .utterance(let u) = $0 { u.layer == .L2 } else { false } }
        }

        XCTAssertTrue(fused)
        let asked = await model.requests.map(\.primary.text)
        XCTAssertEqual(asked, ["modelの中の発話", "次の収録の発話"], "締め切った収録の要求はmodelへ渡らない")
        XCTAssertTrue(try closing.revisions.isEmpty)
        for rig in [holder, next] {
            await rig.session.stop()
            await rig.session.settled()
        }
    }

    func testAFailureCarriesTheOperationKeyAndTheRecoveryIsReportedOnce() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { nil }))
        await rig.session.setWriteFault({ throw CocoaError(.fileWriteOutOfSpace) }, source: .system)

        await rig.session.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000, source: .system)
        await rig.session.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_001_000, source: .system)
        let failed = await rig.log.waitUntil { !$0.isEmpty }
        await rig.session.setWriteFault(nil, source: .system)
        await rig.session.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_002_000, source: .system)
        let recovered = await rig.log.waitUntil { events in
            events.contains { if case .recovered = $0 { true } else { false } }
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(failed)
        XCTAssertTrue(recovered)
        let errors = await rig.log.errors
        XCTAssertEqual(errors.map(\.operation), [.rawAudio(.system)], "失敗が続いても1度だけ")
        let recoveries = await rig.log.recovered
        XCTAssertEqual(recoveries, [.rawAudio(.system)])
        XCTAssertNil(LiveOperation.rawAudio(.system).serveOperation)
        XCTAssertEqual(LiveOperation.transcription(.system).serveOperation, .liveTranscription(.system))
        XCTAssertEqual(LiveOperation.appendLive.serveOperation, .appendLive)
    }

    func testOnlyAFusionWriteFailureStaysInTheLogOnMobile() {
        XCTAssertFalse(LiveOperation.fusionWrite.isShownAsErrorOnMobile, "発話はL1で残るので、画面のエラーにしない")
        for operation in [LiveOperation.appendLive, .rawAudio(.mic), .transcription(.mic), .endRecording] {
            XCTAssertTrue(operation.isShownAsErrorOnMobile)
        }
    }

    func testARecognitionThatDiesIsReportedWithThatSourcesTranscriptionKey() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { nil }))

        await rig.lanes[.system]!.speech.endStream()
        let failed = await rig.log.waitUntil { events in
            events.contains { if case .error = $0 { true } else { false } }
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(failed)
        let errors = await rig.log.errors
        XCTAssertEqual(errors.first?.operation, .transcription(.system))
        XCTAssertEqual(errors.first?.operation.serveOperation?.errorKey, "live.system")
    }

    func testASessionNeedsAtLeastOneLaneAndNeverTwoOfTheSameSource() throws {
        let captureDirectory = root.appendingPathComponent("capture")
        let configuration = LiveRecordingSession.Configuration(
            prefix: "p", outputDirectory: root, deviceID: "d", deviceName: "n", owner: "私")
        XCTAssertThrowsError(
            try LiveRecordingSession(
                configuration: configuration, lanes: [], archive: SessionArchive(), fusion: FusionService(model: { nil }))
        ) { XCTAssertEqual($0 as? LiveRecordingSessionError, .noLanes) }
        let twins = try [makeLane(source: .mic, captureDirectory: captureDirectory).lane, makeLane(source: .mic, captureDirectory: captureDirectory).lane]
        XCTAssertThrowsError(
            try LiveRecordingSession(
                configuration: configuration, lanes: twins, archive: SessionArchive(),
                fusion: FusionService(model: { nil }))
        ) { XCTAssertEqual($0 as? LiveRecordingSessionError, .duplicateSource(.mic)) }
    }

    // MARK: - Macの組み立て（tailの2 lane・引き継ぎ・共有のarchive）

    private static func layers(of events: [LiveRecordingEvent]) -> [Layer] {
        events.compactMap { event -> Layer? in
            if case .utterance(let u) = event { u.layer } else { nil }
        }
    }

    func testEachLanesSegmentsCarryThatLanesOwner() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { nil }))
        await speak(rig, .mic, "マイクの話", index: 0)
        await speak(rig, .system, "システムの話", index: 0)
        _ = await rig.log.waitUntil { events in
            events.filter { if case .utterance = $0 { true } else { false } }.count == 2
        }
        await rig.session.stop()
        await rig.session.settled()

        let segments = try rig.segments
        XCTAssertEqual(segments.filter { $0.source == .mic }.map(\.owner), ["私"], "laneが持たなければ、収録のowner")
        XCTAssertEqual(segments.filter { $0.source == .system }.map(\.owner), ["相手側"], "Macのsystem音声は相手側")
    }

    func testAResumedRecordingContinuesTheSeqWithoutWritingSessionAndDeviceAgain() async throws {
        let prefix = "2026-12-11_153045-mac"
        let first = try await makeRig(prefix: prefix, sources: [.mic], fusion: FusionService(model: { nil }))
        await speak(first, .mic, "一つ目", index: 0)
        await speak(first, .mic, "二つ目", index: 1)
        _ = await first.log.waitUntil { events in
            events.filter { if case .utterance = $0 { true } else { false } }.count == 2
        }
        // 落ちた（session_endが無い）
        await first.session.abort()

        let records = try await SessionArchive().readRecords(prefix: prefix, in: first.documents)
        let restored = Reconciler.restore(from: records, device: "dev-1")
        XCTAssertEqual(restored.lastSeq, 2)
        let second = try await makeRig(
            prefix: prefix, sources: [.mic], fusion: FusionService(model: { nil }), restoring: restored)
        await speak(second, .mic, "三つ目", index: 2)
        _ = await second.log.waitUntil { events in
            events.contains { if case .utterance = $0 { true } else { false } }
        }
        await second.session.stop()
        await second.session.settled()

        let all = try second.records()
        XCTAssertEqual(all.filter { if case .session = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(all.filter { if case .device = $0 { true } else { false } }.count, 1)
        XCTAssertEqual(try second.segments.map(\.seq), [1, 2, 3], "引き継いだ続きから数える")
        XCTAssertEqual(try second.sessionEndCount, 1)
    }

    func testEventsProducedBeforeTheConsumerStartsAreKeptInOrderSoTheStatusCanGoFirst() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { nil }), read: false)
        await speak(rig, .mic, "先に出た発話", index: 0)
        // 受け取りを始める前に、発話は保存まで終わっている
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, try rig.segments.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(try rig.segments.map(\.text), ["先に出た発話"])
        await rig.session.stop()
        await rig.session.settled()

        var events: [LiveRecordingEvent] = []
        for await event in rig.session.events { events.append(event) }
        XCTAssertEqual(Self.layers(of: events), [.L1], "後から読み始めても、発話は失われない")
    }

    func testLateFusionResultsOfAStoppedRecordingArriveAsL2UtterancesAfterItsL1Ones() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { model }))
        await speak(rig, .mic, "最後の発話", index: 0)
        await model.waitForCalls(1)

        // 合成を待たずに閉じる。閉じた後に届いたL2は、同じidの発話の送り直しとして流れる
        await rig.session.stop()
        await model.openGate()
        let lateArrived = await rig.log.waitUntil { events in
            events.contains { if case .utterance(let u) = $0 { u.layer == .L2 } else { false } }
        }
        await rig.session.settled()

        XCTAssertTrue(lateArrived)
        let events = await rig.log.events
        XCTAssertEqual(Self.layers(of: events), [.L1, .L2])
        let utterances = events.compactMap { event -> Utterance? in
            if case .utterance(let u) = event { u } else { nil }
        }
        let l2 = try XCTUnwrap(utterances.last)
        XCTAssertEqual(l2.id, utterances.first?.id, "送り直すのは同じidの発話")
        XCTAssertEqual(l2.text, "最後の発話。")
        XCTAssertEqual(l2.l1Text, "最後の発話", "直す前のL1の文を持つ")
    }

    func testRotatingOnOneSharedArchiveKeepsEachRecordingsLateResultInItsOwnFile() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let shared = FusionService(model: { model })
        let archive = SessionArchive()
        let old = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: shared, archive: archive)
        await speak(old, .mic, "旧収録のマイク", index: 0)
        await model.waitForCalls(1)

        // 区切り: 旧収録を閉じ終えてから、同じarchiveで新収録を始める（FinalizeQueueが見るcurrentPrefixは、その間だけ無い）
        await old.session.stop()
        let betweenPrefix = await archive.currentPrefix
        let new = try await makeRig(
            prefix: "2026-12-11_153100-mac", sources: [.mic, .system], fusion: shared, archive: archive)
        let newPrefix = await archive.currentPrefix
        await speak(new, .system, "新収録のシステム", index: 0)
        try await Task.sleep(for: .milliseconds(100))
        await model.openGate()
        await old.session.settled()
        let oldRevisionLanded = try old.revisions.map(\.text)
        await new.session.stop()
        await new.session.settled()

        XCTAssertNil(betweenPrefix)
        XCTAssertEqual(newPrefix, new.prefix)
        XCTAssertEqual(oldRevisionLanded, ["旧収録のマイク。"], "新収録が始まった後でも、旧収録の遅れた結果は旧収録へ入る")
        XCTAssertEqual(try new.revisions.map(\.text), ["新収録のシステム。"])
        XCTAssertEqual(try old.segments.map(\.seq), [1])
        XCTAssertEqual(try new.segments.map(\.seq), [1], "seqは収録ごとに1から")
        XCTAssertEqual(try old.sessionEndCount, 1)
        XCTAssertEqual(try new.sessionEndCount, 1)
        let finalPrefix = await archive.currentPrefix
        XCTAssertNil(finalPrefix)
    }

    func testAResultThatArrivesAfterTheWaitWasGivenUpIsNotAccepted() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { model }),
            drainTimeout: .milliseconds(100))
        await speak(rig, .mic, "modelの中の発話", index: 0)
        await model.waitForCalls(1)

        await rig.session.stop()
        await rig.session.settled()
        await model.openGate()
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertTrue(try rig.revisions.isEmpty, "待ちを締め切った後に届いた結果は、閉じた収録へ足さない（L3が合成し直す）")
        let events = await rig.log.events
        XCTAssertEqual(Self.layers(of: events), [.L1], "締め切った後の結果は、表示へも送り直さない")
        XCTAssertTrue(
            events.contains { if case .log(let m) = $0 { m.contains("間に合わなかった") } else { false } },
            "待ちの上限を過ぎたことはlogに残る")
        let final = try String(contentsOf: rig.documents.appendingPathComponent("\(rig.prefix).final.md"), encoding: .utf8)
        XCTAssertTrue(final.contains("modelの中の発話") && !final.contains("modelの中の発話。"))
    }

    func testTheWaitForFusionResultsEndsOneDrainTimeoutAfterStopBeganEvenWhenLanesTookTimeToFinish() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { model }),
            drainTimeout: .milliseconds(600))
        await speak(rig, .mic, "modelの中の発話", index: 0)
        await model.waitForCalls(1)
        await rig.lanes[.mic]!.speech.setFinishDelay(.milliseconds(500))

        let started = ContinuousClock.now
        await rig.session.stop()
        await rig.session.settled()
        let elapsed = ContinuousClock.now - started

        XCTAssertLessThan(elapsed, .milliseconds(900), "laneの出し切りに使った時間も、待ちの上限の中に入る（足すと約1100ms）")
        await model.openGate()
    }

    func testWithoutLiveFusionTheL1IsKeptAndNothingIsSentToFusion() async throws {
        let model = appending()
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-ios", sources: [.mic], fusion: FusionService(model: { model }),
            liveFusion: false)
        await speak(rig, .mic, "合成へ送らない発話", index: 0)
        let saved = await rig.log.waitUntil { events in
            events.contains { if case .utterance = $0 { true } else { false } }
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(saved)
        let requests = await model.requests
        XCTAssertEqual(requests.count, 0)
        XCTAssertEqual(try rig.segments.map(\.text), ["合成へ送らない発話"])
        XCTAssertEqual(try rig.revisions.count, 0)
        let events = await rig.log.events
        XCTAssertEqual(Self.layers(of: events), [.L1])
    }

    func testWithoutLiveFusionStopDoesNotWaitForFusion() async throws {
        let model = FakeFusionModel(gateOpen: false) { FusionReply(text: $0.primary.text + "。", basis: .speech) }
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-ios", sources: [.mic], fusion: FusionService(model: { model }),
            drainTimeout: .seconds(5), liveFusion: false)
        await speak(rig, .mic, "待たない発話", index: 0)
        let saved = await rig.log.waitUntil { events in
            events.contains { if case .utterance = $0 { true } else { false } }
        }

        let started = ContinuousClock.now
        await rig.session.stop()
        await rig.session.settled()
        let elapsed = ContinuousClock.now - started

        XCTAssertTrue(saved)
        XCTAssertLessThan(elapsed, .seconds(1), "合成の待ちが空なので、drainTimeout（5秒）を待たずに閉じる")
        await model.openGate()
    }

    func testTheSessionRecordStartsAtTheGivenTimeSoAResumedRecordingKeepsItsPrefixTime() async throws {
        let startedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { nil }),
            startedAt: startedAt)
        await rig.session.stop()
        await rig.session.settled()

        let started = try rig.records().compactMap { record -> Int64? in
            if case .session(let session) = record { session.started } else { nil }
        }
        XCTAssertEqual(started, [1_800_000_000_000])
    }

    func testResultsThatFinishInTimeAreWrittenBeforeSettledReturns() async throws {
        let model = appending()
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { model }))
        await speak(rig, .mic, "間に合う発話", index: 0)
        await model.waitForCalls(1)
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertEqual(try rig.revisions.map(\.text), ["間に合う発話。"])
    }

    func testAFailureToWriteAFusionResultWhileRecordingIsAnErrorWithItsOwnKeyAndRecoversOnTheNextWrite() async throws {
        let model = appending()
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { model }))
        await rig.session.setRevisionWriteFault { throw CocoaError(.fileWriteOutOfSpace) }
        await speak(rig, .mic, "書けない合成", index: 0)
        let failed = await rig.log.waitUntil { events in
            events.contains { if case .error = $0 { true } else { false } }
        }
        await rig.session.setRevisionWriteFault(nil)
        await speak(rig, .mic, "書ける合成", index: 1)
        let recovered = await rig.log.waitUntil { events in
            events.contains { if case .recovered = $0 { true } else { false } }
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(failed)
        XCTAssertTrue(recovered)
        let errors = await rig.log.errors
        XCTAssertEqual(errors.map(\.operation), [.fusionWrite])
        XCTAssertEqual(errors.first?.operation.serveOperation, .appendLive, "Macは収録の記録の書き込みの失敗のkeyで伝える")
        let recoveries = await rig.log.recovered
        XCTAssertEqual(recoveries, [.fusionWrite])
        XCTAssertEqual(try rig.revisions.map(\.text), ["書ける合成。"], "書けなかった結果はL1のまま")
        XCTAssertFalse(errors.contains { $0.message.contains("書けない合成") }, "本文はerrorの文へ入れない")
    }

    func testAFailedSecondLaneStartAbortsTheLaneThatAlreadyStartedAndClosesTheArchive() async throws {
        let archive = SessionArchive()
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let captureDirectory = root.appendingPathComponent("capture/p", isDirectory: true)
        try FileManager.default.createDirectory(at: captureDirectory, withIntermediateDirectories: true)
        let mic = try makeLane(source: .mic, captureDirectory: captureDirectory)
        let system = try makeLane(source: .system, captureDirectory: captureDirectory)
        await system.speech.setStartError(CocoaError(.fileReadUnknown))
        let session = try LiveRecordingSession(
            configuration: .init(
                prefix: "2026-12-11_153045-mac", outputDirectory: documents, deviceID: "d", deviceName: "n", owner: "私"),
            lanes: [mic.lane, system.lane], archive: archive, fusion: FusionService(model: { nil }))

        do {
            try await session.begin()
            XCTFail("2本目のlaneが始められないので、beginは投げる")
        } catch {}

        let micCancelled = await mic.speech.cancelled
        XCTAssertTrue(micCancelled, "始めた1本目は打ち切る")
        let current = await archive.currentPrefix
        XCTAssertNil(current, "書きかけの収録は閉じる")
        var drained = 0
        for await _ in session.events { drained += 1 }
        XCTAssertEqual(drained, 0, "eventsは閉じている")
        let sessionEnd = try? String(
            contentsOf: documents.appendingPathComponent("2026-12-11_153045-mac.timed.jsonl"), encoding: .utf8)
        XCTAssertFalse(sessionEnd?.contains("session_end") ?? false, "始められなかった収録にsession_endは書かない")
        do {
            try await session.begin()
            XCTFail("失敗した収録は始め直せない")
        } catch {
            XCTAssertEqual(error as? LiveRecordingSessionError, .notIdle)
        }
    }

    func testStoppingWhileFeedingTwoLanesKeepsExactlyTheAcceptedAudioOnDisk() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic, .system], fusion: FusionService(model: { nil }))
        let chunk = 1_600
        let session = rig.session
        let feeders = [Source.mic, .system].map { source in
            Task { () -> Int in
                var accepted = 0
                for index in 0..<200 {
                    if await session.feed(
                        samples: [Float](repeating: 0.1, count: chunk), bufferStartMS: 1_000_000 + Int64(index) * 100,
                        source: source) != nil
                    {
                        accepted += 1
                    }
                }
                return accepted
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        await session.stop()
        await session.settled()
        var acceptedBySource: [Source: Int] = [:]
        for (source, feeder) in zip([Source.mic, .system], feeders) { acceptedBySource[source] = await feeder.value }

        for source in [Source.mic, .system] {
            let pcm = root.appendingPathComponent("capture/\(rig.prefix)/\(source.rawValue).pcm")
            let onDisk = CapturePCM.decode(try Data(contentsOf: pcm)).count
            XCTAssertEqual(onDisk, (acceptedBySource[source] ?? 0) * chunk, "\(source)は、受け付けた音声だけが過不足なく残る")
        }
        XCTAssertEqual(try rig.sessionEndCount, 1)
    }

    func testAFailureToRewindRawAudioIsReportedAndRecoversWhenTheNextWriteSucceeds() async throws {
        let rig = try await makeRig(
            prefix: "2026-12-11_153045-mac", sources: [.mic], fusion: FusionService(model: { nil }))
        await rig.session.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
        let taken = await rig.session.checkpoint()
        let checkpoint = try XCTUnwrap(taken)
        await rig.session.setRollbackFault({ throw CocoaError(.fileWriteOutOfSpace) })
        await rig.session.rollback(to: checkpoint)
        let failed = await rig.log.waitUntil { !$0.isEmpty }
        await rig.session.setRollbackFault(nil)
        await rig.session.feed(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_001_000)
        let recovered = await rig.log.waitUntil { events in
            events.contains { if case .recovered = $0 { true } else { false } }
        }
        await rig.session.stop()
        await rig.session.settled()

        XCTAssertTrue(failed)
        XCTAssertTrue(recovered)
        let errors = await rig.log.errors
        XCTAssertEqual(errors.map(\.operation), [.rawAudio(.mic)])
        let recoveries = await rig.log.recovered
        XCTAssertEqual(recoveries, [.rawAudio(.mic)])
    }
}
