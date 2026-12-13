#if canImport(Speech)
import Foundation
import NotetakeCore
import NotetakeEngine
import Testing

@testable import notetaked

// MARK: - 偽物

/// イベント・望む状態の書き込み・ライブ処理の開始と終了を、1本の時系列に残す
private final class Timeline: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    var all: [String] { lock.withLock { entries } }

    func add(_ entry: String) { lock.withLock { entries.append(entry) } }

    func index(of entry: String) -> Int? { all.firstIndex(of: entry) }

    func count(of entry: String) -> Int { all.filter { $0 == entry }.count }

    func contains(_ entry: String) -> Bool { index(of: entry) != nil }

    func containsEntry(withPrefix prefix: String) -> Bool { all.contains { $0.hasPrefix(prefix) } }

    /// `first`が`second`より前にある（どちらも無ければfalse）
    func precedes(_ first: String, _ second: String) -> Bool {
        guard let a = index(of: first), let b = index(of: second) else { return false }
        return a < b
    }
}

private final class FakeSink: ServeEventSink, @unchecked Sendable {
    let timeline: Timeline
    private let lock = NSLock()
    private var stored: [Event] = []
    private var held: (labelPrefix: String, gate: Gate)?

    init(timeline: Timeline) { self.timeline = timeline }

    var events: [Event] { lock.withLock { stored } }

    /// 以後、`labelPrefix`で始まるeventは、記録した後に返らず、返す返さないを返した`Gate`が決める。
    /// 送りの`await`の途中で別のコマンドを割り込ませるために使う
    func hold(labelPrefix: String) -> Gate {
        let gate = Gate(open: false)
        lock.withLock { held = (labelPrefix, gate) }
        return gate
    }

    func send(_ event: Event) async {
        let label = Self.label(event)
        let gate = lock.withLock {
            stored.append(event)
            return held.flatMap { label.hasPrefix($0.labelPrefix) ? $0.gate : nil }
        }
        timeline.add(label)
        await gate?.wait()
    }

    static func label(_ event: Event) -> String {
        switch event {
        case .status(let status):
            return status.recording ? "status:rec:\(status.prefix ?? "")" : "status:stopped"
        case .error(let message, let key):
            return "error:\(key ?? "-"):\(message)"
        case .resolved(let key):
            return "resolved:\(key)"
        case .log(let message):
            return "log:\(message)"
        case .finalizeState(let state):
            return "final:\(state.phase):\(state.prefix)"
        case .utterance(let utterance):
            return "utterance:\(utterance.text)"
        default:
            return "event"
        }
    }

    var errorMessages: [String] {
        events.compactMap {
            if case .error(let message, _) = $0 { return message }
            return nil
        }
    }
}

private struct Boom: Error {}

private final class FakeFiles: CaptureStateFiles, @unchecked Sendable {
    let timeline: Timeline
    private let lock = NSLock()
    private var desired: CaptureDesiredState?
    private var desiredReadFails = false
    private var recordingWritesFail = false
    private var stopWritesFail = false
    private var actualReadFails = false
    private var infoDirectories: Set<String> = []
    private var writtenInfoDirectories: [String] = []

    init(timeline: Timeline) { self.timeline = timeline }

    func seedDesired(_ state: CaptureDesiredState?) { lock.withLock { desired = state } }
    func failDesiredReads() { lock.withLock { desiredReadFails = true } }
    func setRecordingWritesFail(_ fail: Bool) { lock.withLock { recordingWritesFail = fail } }
    func setStopWritesFail(_ fail: Bool) { lock.withLock { stopWritesFail = fail } }
    func failActualReads() { lock.withLock { actualReadFails = true } }
    var currentDesired: CaptureDesiredState? { lock.withLock { desired } }
    var writtenSessionInfoDirectories: [String] { lock.withLock { writtenInfoDirectories } }

    func readDesired() throws -> CaptureDesiredState? {
        try lock.withLock {
            if desiredReadFails { throw Boom() }
            return desired
        }
    }

    func writeDesired(_ state: CaptureDesiredState) throws {
        let failing = lock.withLock { state.recording == nil ? stopWritesFail : recordingWritesFail }
        if failing {
            timeline.add("desired-failed:\(state.recording?.prefix ?? "stopped")")
            throw Boom()
        }
        lock.withLock { desired = state }
        timeline.add("desired:\(state.recording?.prefix ?? "stopped")")
    }

    func readActual() throws -> CaptureActualState? {
        if lock.withLock({ actualReadFails }) { throw Boom() }
        return nil
    }

    func writeSessionInfo(_ info: CaptureSessionInfo, sessionDirectory: URL) throws {
        lock.withLock {
            infoDirectories.insert(sessionDirectory.path)
            writtenInfoDirectories.append(sessionDirectory.path)
        }
    }

    func sessionInfoExists(sessionDirectory: URL) -> Bool {
        lock.withLock { infoDirectories.contains(sessionDirectory.path) }
    }
}

private actor Gate {
    private var isOpen: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(open: Bool) { isOpen = open }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
    }
}

/// `stop()`は、ゲートを外から開けるまで返らない（閉じる途中の収録を作るため）
private final class FakeLiveRecording: ServeLiveRecording, @unchecked Sendable {
    let prefix: String
    let timeline: Timeline
    let gate: Gate
    let events: AsyncStream<LiveRecordingEvent>
    private let continuation: AsyncStream<LiveRecordingEvent>.Continuation
    private let lock = NSLock()
    private var restoredSeqValue: Int?
    private let beginError: Error?
    private let stopFailure: LiveFailure?
    private let initialEvents: [LiveRecordingEvent]

    init(
        prefix: String, timeline: Timeline, holdsStop: Bool, beginError: Error?, stopFailure: LiveFailure?,
        initialEvents: [LiveRecordingEvent]
    ) {
        self.prefix = prefix
        self.timeline = timeline
        gate = Gate(open: !holdsStop)
        (events, continuation) = AsyncStream.makeStream()
        self.beginError = beginError
        self.stopFailure = stopFailure
        self.initialEvents = initialEvents
    }

    var restoredSeq: Int? { lock.withLock { restoredSeqValue } }

    func restore(reconciler: Reconciler, seq: Int) async throws {
        lock.withLock { restoredSeqValue = seq }
        timeline.add("restore:\(prefix)")
    }

    func begin() async throws {
        timeline.add("begin:\(prefix)")
        if let beginError {
            continuation.finish()
            throw beginError
        }
        for event in initialEvents { continuation.yield(event) }
    }

    func stop() async -> LiveFailure? {
        timeline.add("stop-start:\(prefix)")
        await gate.wait()
        timeline.add("stop-end:\(prefix)")
        continuation.finish()
        return stopFailure
    }

    func releaseStop() async { await gate.open() }
}

private final class FakeLiveFactory: ServeLiveFactory, @unchecked Sendable {
    let timeline: Timeline
    private let lock = NSLock()
    private var holdsStopValue = false
    private var failLanesValue = false
    private var failMakeSessionValue = false
    private var beginFailures: Set<String> = []
    private var stopFailures: [String: LiveFailure] = [:]
    private var firstEvents: [LiveRecordingEvent] = []
    private var requests: [Bool] = []
    private var sourceOptions: [ServeSourceOption] = []
    private var made: [String: FakeLiveRecording] = [:]
    private var lanesGate: Gate?

    init(timeline: Timeline) { self.timeline = timeline }

    /// 以後の`makeLanes`は、`releaseLanes()`まで返らない（`start`が`await`の途中で止まっている時を作る）
    func holdLanes() { lock.withLock { lanesGate = Gate(open: false) } }
    func releaseLanes() async { await lock.withLock { lanesGate }?.open() }

    func holdStops() { lock.withLock { holdsStopValue = true } }
    func failLanes() { lock.withLock { failLanesValue = true } }
    func failMakeSession() { lock.withLock { failMakeSessionValue = true } }
    func failBegin(of prefix: String) { lock.withLock { _ = beginFailures.insert(prefix) } }
    func failStop(of prefix: String, _ failure: LiveFailure) { lock.withLock { stopFailures[prefix] = failure } }
    func emitOnBegin(_ events: [LiveRecordingEvent]) { lock.withLock { firstEvents = events } }

    /// `makeLanes`に渡された`startAtEnd`を、呼ばれた順に
    var startAtEndRequests: [Bool] { lock.withLock { requests } }

    /// `makeLanes`に渡された`sourceOption`を、呼ばれた順に
    var sourceOptionRequests: [ServeSourceOption] { lock.withLock { sourceOptions } }

    func session(_ prefix: String) -> FakeLiveRecording? { lock.withLock { made[prefix] } }

    func makeLanes(
        sourceOption: ServeSourceOption, sessionDirectory: URL, startAtEnd: Bool, glossary: Glossary
    ) async throws -> any ServeLiveLanes {
        let fail = lock.withLock {
            requests.append(startAtEnd)
            sourceOptions.append(sourceOption)
            return failLanesValue
        }
        timeline.add("lanes:\(sessionDirectory.lastPathComponent)")
        await lock.withLock { lanesGate }?.wait()
        if fail { throw Boom() }
        return FakeLiveLanes(factory: self)
    }

    fileprivate func makeSession(prefix: String) throws -> any ServeLiveRecording {
        timeline.add("session:\(prefix)")
        let state = lock.withLock {
            (failMakeSessionValue, holdsStopValue, beginFailures.contains(prefix), stopFailures[prefix], firstEvents)
        }
        if state.0 { throw Boom() }
        let recording = FakeLiveRecording(
            prefix: prefix, timeline: timeline, holdsStop: state.1, beginError: state.2 ? Boom() : nil,
            stopFailure: state.3, initialEvents: state.4)
        lock.withLock { made[prefix] = recording }
        return recording
    }
}

private struct FakeLiveLanes: ServeLiveLanes {
    let factory: FakeLiveFactory

    func makeSession(prefix: String, glossary: Glossary) throws -> any ServeLiveRecording {
        try factory.makeSession(prefix: prefix)
    }
}

// MARK: - 組み立て

private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

private func prefix(_ offsetSeconds: Double) -> String {
    SessionStore.prefix(for: baseDate.addingTimeInterval(offsetSeconds), timeZone: .current)
}

private struct Rig {
    let session: ServeSession
    let timeline: Timeline
    let sink: FakeSink
    let files: FakeFiles
    let live: FakeLiveFactory
    let finalizer: FinalizeQueue
    let archive: SessionArchive
    let output: URL
    private let root: URL

    /// 時刻は固定する（同じ秒の中の開始と区切りを作るため）
    init(sourceOption: ServeSourceOption = .mic) {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("serve-order-\(UUID().uuidString)")
        output = root.appendingPathComponent("out")
        let rawBase = root.appendingPathComponent("raw")
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        timeline = Timeline()
        sink = FakeSink(timeline: timeline)
        files = FakeFiles(timeline: timeline)
        live = FakeLiveFactory(timeline: timeline)
        archive = SessionArchive(timeZone: .current)
        let sink = self.sink
        let fusion = FusionService(model: { nil })
        finalizer = FinalizeQueue(
            dependencies: FinalizeQueue.Dependencies(
                archive: archive, deviceID: "mac1", rawBase: rawBase,
                runChild: { _, _, _, _ in throw Boom() },
                readActual: { nil },
                now: { baseDate },
                // 再試行の待ちと空き待ちは、取り消されるまで返さない（確定の失敗の再試行が、時系列を汚さないように）
                sleep: { _ in try await Task.sleep(for: .seconds(3600)) },
                emit: { await sink.send($0) },
                fusion: fusion))
        session = ServeSession(
            outputDirectory: output, owner: "山田太郎", sourceOption: sourceOption,
            control: sink, device: DeviceIdentity(id: "mac1", name: "テストのMac"), archive: archive,
            finalizer: finalizer, files: files,
            liveFactory: live, now: { baseDate }, captureWatchInterval: nil)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// 終わった収録（発話が1件）を、出力先へ用意する。続きから再開する収録の`timed.jsonl`になる
    func seedRecords(prefix: String) async throws {
        await archive.begin(prefix: prefix, in: output)
        try await archive.appendLive(.session(SessionRecord(id: prefix, started: 500, owner: "山田太郎")))
        try await archive.appendLive(
            .segment(
                Segment(
                    id: UUID(), session: prefix, seq: 1, device: "mac1", deviceName: "n", owner: "山田太郎",
                    platform: .mac, source: .mic, input: InputDevice(name: "mic", uid: "m", spatial: false),
                    start: 1_000, end: 2_000, text: "暫定の発話")))
        try await archive.endCurrent(endedMS: 9_000)
    }
}

/// `Utterance`の初期化子は公開されていないので、`Reconciler`が作る発話を使う
private func utterance(_ text: String) -> Utterance {
    var reconciler = Reconciler()
    let segment = Segment(
        id: UUID(), session: "s", seq: 1, device: "mac1", deviceName: "n", owner: "山田太郎", platform: .mac,
        source: .mic, input: InputDevice(name: "mic", uid: "m", spatial: false), start: 1_000, end: 2_000, text: text)
    return reconciler.apply(.segment(segment))[0]
}

private func waitUntil(_ condition: @Sendable () async -> Bool) async {
    for _ in 0..<1000 {
        if await condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
}

private func waitFor(_ entry: String, in timeline: Timeline) async {
    await waitUntil { timeline.contains(entry) }
}

/// ここまでに何も起きていないことを、少し待ってから確かめる（起きるなら、この間に起きる）
private func settle() async {
    try? await Task.sleep(for: .milliseconds(100))
}

// MARK: - 1. 停止

@Test func stopSendsStoppedStatusAndDesiredStopBeforeLiveClosed() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.stop)
    await waitFor("stop-start:\(p0)", in: rig.timeline)

    #expect(
        rig.timeline.all == [
            "desired:\(p0)", "lanes:\(p0)", "status:rec:\(p0)", "session:\(p0)", "begin:\(p0)",
            "desired:stopped", "status:stopped", "stop-start:\(p0)",
        ])
    await rig.live.session(p0)?.releaseStop()
    await waitFor("final:waiting:\(p0)", in: rig.timeline)
    #expect(rig.timeline.precedes("stop-end:\(p0)", "final:waiting:\(p0)"))
}

// MARK: - 2. 区切り

@Test func rotateNeverEmitsRecordingFalse() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let p0 = prefix(0)
    let p1 = prefix(1)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.rotate)
    await waitFor("stop-start:\(p0)", in: rig.timeline)
    await rig.live.session(p0)?.releaseStop()
    await waitFor("begin:\(p1)", in: rig.timeline)

    #expect(!rig.timeline.contains("status:stopped"))
    #expect(!rig.timeline.containsEntry(withPrefix: "desired:stopped"))
    #expect(rig.timeline.contains("status:rec:\(p1)"))
}

@Test func rotateStatusPrecedesTheOldRecordingFinishingAndTheNewLiveBeginsOnlyAfterOldClosed() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let p0 = prefix(0)
    let p1 = prefix(1)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.rotate)
    await waitFor("stop-start:\(p0)", in: rig.timeline)
    await waitFor("status:rec:\(p1)", in: rig.timeline)
    await settle()
    #expect(!rig.timeline.contains("stop-end:\(p0)"))
    #expect(!rig.timeline.contains("begin:\(p1)"), "旧収録を閉じ終える前に、新しい収録のライブ処理を始めてはいけない")

    await rig.live.session(p0)?.releaseStop()
    await waitFor("begin:\(p1)", in: rig.timeline)
    #expect(rig.timeline.precedes("desired:\(p1)", "stop-end:\(p0)"))
    #expect(rig.timeline.precedes("status:rec:\(p1)", "stop-end:\(p0)"))
    #expect(rig.timeline.precedes("stop-end:\(p0)", "begin:\(p1)"))
    #expect(rig.timeline.precedes("final:waiting:\(p0)", "begin:\(p1)"))
}

@Test func rotateEnqueuesTheOldRecordingEvenWhenTheNewOneFailsToStart() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    let p1 = prefix(1)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)
    rig.files.setRecordingWritesFail(true)

    await rig.session.handle(.rotate)
    await waitFor("final:waiting:\(p0)", in: rig.timeline)

    #expect(rig.timeline.contains("desired-failed:\(p1)"))
    #expect(rig.timeline.contains("desired:stopped"))
    #expect(rig.timeline.contains("status:stopped"))
    #expect(!rig.timeline.contains("begin:\(p1)"))
    #expect(rig.timeline.contains("stop-end:\(p0)"))
}

@Test func rotateEnqueuesTheOldRecordingEvenWhenClosingItFails() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    rig.live.failStop(of: p0, LiveFailure(operation: .endRecording, message: "収録の終了を書けません"))
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.rotate)
    await waitFor("final:waiting:\(p0)", in: rig.timeline)

    let failure = rig.timeline.all.first { $0.hasPrefix("error:") && $0.contains("収録の終了を書けません") }
    #expect(failure != nil)
    // 閉じる失敗は、確定の順番待ちへ入れる前に伝える（確定が先に終わっても、後から失敗で上書きされない）
    if let failure {
        #expect(rig.timeline.precedes(failure, "final:waiting:\(p0)"))
    }
}

// MARK: - 3. 区切りの連打

@Test func rotateTwiceClosesEachOldRecordingOnceAndEnqueuesBoth() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let (p0, p1, p2) = (prefix(0), prefix(1), prefix(2))
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.rotate)
    await rig.session.handle(.rotate)
    await waitFor("stop-start:\(p0)", in: rig.timeline)
    await rig.live.session(p0)?.releaseStop()
    await waitFor("stop-start:\(p1)", in: rig.timeline)
    await rig.live.session(p1)?.releaseStop()
    await waitFor("begin:\(p2)", in: rig.timeline)
    await waitFor("final:waiting:\(p1)", in: rig.timeline)

    for prefix in [p0, p1] {
        #expect(rig.timeline.count(of: "stop-start:\(prefix)") == 1)
        #expect(rig.timeline.count(of: "stop-end:\(prefix)") == 1)
        #expect(rig.timeline.count(of: "final:waiting:\(prefix)") == 1)
    }
    #expect(rig.timeline.precedes("stop-end:\(p1)", "begin:\(p2)"))
    #expect(!rig.timeline.contains("status:stopped"))
}

@Test func pollDuringRotateNeverEmitsStoppedStatusOrStopsDesiredState() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let (p0, p1) = (prefix(0), prefix(1))
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    // 新しい収録のlaneの作成で`rotate`を止める。ここは`recording = false`にした後・新しい収録へ移る前の窓
    rig.live.holdLanes()
    let rotating = Task { await rig.session.handle(.rotate) }
    await waitFor("lanes:\(p1)", in: rig.timeline)
    let statusesBefore = rig.timeline.all.filter { $0.hasPrefix("status:") }
    await rig.session.pollCaptureActualOnce()

    #expect(!rig.timeline.contains("status:stopped"), "区切りの途中で、収録していないstatusを送ってはいけない")
    #expect(!rig.timeline.containsEntry(withPrefix: "desired:stopped"))
    #expect(rig.timeline.all.filter { $0.hasPrefix("status:") } == statusesBefore)

    await rig.live.releaseLanes()
    await rotating.value
    await waitFor("begin:\(p1)", in: rig.timeline)
    #expect(rig.files.currentDesired?.recording?.prefix == p1)
}

@Test func laneCreationReceivesTheSessionsSourceOption() async throws {
    let rig = Rig(sourceOption: .both)
    defer { rig.cleanUp() }
    await rig.session.handle(.start)
    await waitFor("begin:\(prefix(0))", in: rig.timeline)

    #expect(rig.live.sourceOptionRequests == [.both])
}

// MARK: - 4. 新しい収録の.statusが最初の出来事より先

@Test func statusPrecedesFirstLiveEventOfNewRecording() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.emitOnBegin([.utterance(utterance("最初の出来事"))])
    let p0 = prefix(0)
    // `.status`の送りを止め、その間にライブ処理が始まらない（始まれば最初の発話が`.status`より先に届き得る）ことを見る
    let gate = rig.sink.hold(labelPrefix: "status:rec:\(p0)")
    let starting = Task { await rig.session.handle(.start) }
    await waitFor("status:rec:\(p0)", in: rig.timeline)
    await settle()

    #expect(!rig.timeline.contains("begin:\(p0)"), "`.status`を送り終える前に、ライブ処理を始めてはいけない")
    #expect(!rig.timeline.contains("utterance:最初の出来事"))

    await gate.open()
    await starting.value
    await waitFor("utterance:最初の出来事", in: rig.timeline)
    #expect(rig.timeline.precedes("status:rec:\(p0)", "begin:\(p0)"))
    #expect(rig.timeline.precedes("status:rec:\(p0)", "utterance:最初の出来事"))
}

@Test func statusOfARotatedRecordingPrecedesItsFirstLiveEvent() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.emitOnBegin([.utterance(utterance("最初の出来事"))])
    let p1 = prefix(1)
    await rig.session.handle(.start)
    await waitFor("utterance:最初の出来事", in: rig.timeline)
    await rig.session.handle(.rotate)
    await waitFor("begin:\(p1)", in: rig.timeline)
    await waitUntil { rig.timeline.count(of: "utterance:最初の出来事") == 2 }

    #expect(rig.timeline.precedes("status:rec:\(p1)", "begin:\(p1)"))
    let secondEvent = rig.timeline.all.lastIndex(of: "utterance:最初の出来事")
    #expect(secondEvent != nil)
    #expect(secondEvent.map { $0 > (rig.timeline.index(of: "status:rec:\(p1)") ?? .max) } == true)
}

// MARK: - 5. resume

private func desiredRecording(_ prefix: String) -> CaptureDesiredState {
    CaptureDesiredState(
        recording: .init(prefix: prefix, directory: "/tmp/notetake-capture/\(prefix)"), sources: [.mic],
        pinnedInputUID: nil)
}

@Test func resumeWithRecordsStartsAtEndAndRestores() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let old = "2026-12-14_090000"
    try await rig.seedRecords(prefix: old)
    rig.files.seedDesired(desiredRecording(old))

    await rig.session.resumeIfRecording()
    await waitFor("begin:\(old)", in: rig.timeline)

    #expect(rig.live.startAtEndRequests == [true])
    #expect(rig.live.session(old)?.restoredSeq == 1)
    #expect(rig.timeline.precedes("status:rec:\(old)", "restore:\(old)"))
    #expect(rig.timeline.precedes("restore:\(old)", "begin:\(old)"))
    await waitFor("log:resumed \(old)", in: rig.timeline)
    #expect(rig.files.writtenSessionInfoDirectories == ["/tmp/notetake-capture/\(old)"])
    // 引き継ぎでは、望む状態を書き直さない（取り込みを途切れさせない）
    #expect(!rig.timeline.containsEntry(withPrefix: "desired:"))
}

@Test func resumeWithoutTimedStartsFromHead() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let old = "2026-12-14_090000"
    rig.files.seedDesired(desiredRecording(old))

    await rig.session.resumeIfRecording()
    await waitFor("begin:\(old)", in: rig.timeline)

    #expect(rig.live.startAtEndRequests == [false])
    #expect(rig.live.session(old)?.restoredSeq == nil)
    #expect(rig.timeline.contains("status:rec:\(old)"))
    #expect(!rig.timeline.contains("restore:\(old)"))
    #expect(!rig.timeline.containsEntry(withPrefix: "error:"))
}

@Test func resumeWithUnreadableDesiredReportsAndDoesNothing() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.files.failDesiredReads()

    await rig.session.resumeIfRecording()
    await settle()

    #expect(rig.sink.errorMessages.contains { $0.contains("failed to read capture desired state") })
    #expect(rig.live.startAtEndRequests.isEmpty)
    #expect(!rig.timeline.containsEntry(withPrefix: "status:"))
    #expect(!rig.timeline.containsEntry(withPrefix: "desired:"))
}

@Test func resumeWhenDesiredStateIsNotRecordingDoesNothing() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.files.seedDesired(CaptureDesiredState(recording: nil, sources: [], pinnedInputUID: nil))

    await rig.session.resumeIfRecording()
    await settle()

    #expect(rig.live.startAtEndRequests.isEmpty)
    #expect(rig.timeline.all.isEmpty)
}

// MARK: - 6. ライブ処理を始められなかった時

@Test func laneCreationFailureSurfacesBeforeStatusAndRevertsDesiredToStopped() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.failLanes()
    let p0 = prefix(0)

    await rig.session.handle(.start)

    #expect(rig.timeline.all.contains { $0.hasPrefix("error:") && $0.contains("failed to start live transcription") })
    #expect(rig.timeline.contains("desired:stopped"))
    #expect(!rig.timeline.containsEntry(withPrefix: "status:"))
    #expect(!rig.timeline.contains("session:\(p0)"))
}

@Test func sessionCreationFailureSurfacesAfterStatusAndRevertsToStopped() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.failMakeSession()
    let p0 = prefix(0)

    await rig.session.handle(.start)
    await waitFor("status:stopped", in: rig.timeline)

    #expect(rig.timeline.precedes("status:rec:\(p0)", "session:\(p0)"))
    #expect(rig.timeline.all.contains { $0.hasPrefix("error:") && $0.contains("failed to start live transcription") })
    #expect(rig.timeline.precedes("session:\(p0)", "desired:stopped"))
    #expect(rig.timeline.precedes("desired:stopped", "status:stopped"))
}

@Test func beginFailureWhileStillCurrentRevertsToStopped() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    rig.live.failBegin(of: p0)

    await rig.session.handle(.start)
    await waitFor("status:stopped", in: rig.timeline)

    #expect(rig.timeline.precedes("status:rec:\(p0)", "begin:\(p0)"))
    #expect(rig.timeline.precedes("begin:\(p0)", "desired:stopped"))
    #expect(rig.timeline.precedes("desired:stopped", "status:stopped"))
    #expect(rig.files.currentDesired?.recording == nil)
    #expect(rig.timeline.all.contains { $0.hasPrefix("error:") && $0.contains("failed to start live transcription") })
}

@Test func beginFailureAfterStopDoesNotWriteAgain() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let (p0, p1) = (prefix(0), prefix(1))
    rig.live.failBegin(of: p1)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)
    // 旧収録p0の閉じ待ちの後ろに、p1の始めが並ぶ。その間に止める指示が来る
    await rig.session.handle(.rotate)
    await rig.session.handle(.stop)
    await waitFor("stop-start:\(p0)", in: rig.timeline)

    await rig.live.session(p0)?.releaseStop()
    await waitFor("begin:\(p1)", in: rig.timeline)
    await waitUntil { rig.sink.errorMessages.contains { $0.contains("failed to start live transcription") } }
    // quitは、裏の閉じる・始める仕事が全部終わるまで待つ。`beginLive`の失敗の後始末が終わった後に数える
    await rig.session.handle(.quit)

    #expect(rig.timeline.count(of: "desired:stopped") == 1)
    #expect(rig.timeline.count(of: "status:stopped") == 1)
}

// MARK: - 7. 望む状態の停止を書けなかった時

@Test func desiredStopWriteFailureRetriesUntilWritten() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)
    rig.files.setStopWritesFail(true)

    await rig.session.handle(.stop)
    #expect(rig.sink.errorMessages.contains { $0.contains("failed to write capture desired state") })
    #expect(rig.timeline.contains("status:stopped"))

    await rig.session.pollCaptureActualOnce()
    #expect(!rig.timeline.contains("desired:stopped"), "書けない間は、書き直しを続ける")
    #expect(rig.timeline.count(of: "desired-failed:stopped") == 2)

    rig.files.setStopWritesFail(false)
    await rig.session.pollCaptureActualOnce()
    #expect(rig.timeline.count(of: "desired:stopped") == 1)
    #expect(rig.timeline.contains("log:capture desired stateを停止へ書き直しました"))

    await rig.session.pollCaptureActualOnce()
    #expect(rig.timeline.count(of: "desired:stopped") == 1, "書けた後は書き直さない")
}

@Test func startCancelsPendingDesiredStopRetry() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let (p0, p1) = (prefix(0), prefix(1))
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)
    rig.files.setStopWritesFail(true)
    await rig.session.handle(.stop)
    #expect(rig.timeline.contains("desired-failed:stopped"))
    rig.files.setStopWritesFail(false)

    // 2回目の`start`を、望む状態の「収録中」を書いた後、収録中へ移る前の`await`（laneの作成）で止める。
    // 収録中へ移った後は書き直しの分岐へ入らないので、この間でしか、取り下げ忘れの書き直しは上書きできない
    rig.live.holdLanes()
    let starting = Task { await rig.session.handle(.start) }
    await waitFor("lanes:\(p1)", in: rig.timeline)
    await rig.session.pollCaptureActualOnce()

    #expect(rig.timeline.contains("desired:\(p1)"))
    #expect(!rig.timeline.contains("desired:stopped"), "新しい収録の望む状態を、取り下げ忘れた停止の書き直しで上書きしてはいけない")
    #expect(rig.files.currentDesired?.recording?.prefix == p1)

    await rig.live.releaseLanes()
    await starting.value
    await rig.session.pollCaptureActualOnce()
    #expect(rig.files.currentDesired?.recording?.prefix == p1)
}

// MARK: - 8. quit

@Test func quitWaitsForClosingThenShutsDownFinalizer() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    let finished = Flag()
    let timeline = rig.timeline
    let quit = Task {
        await rig.session.handle(.quit)
        timeline.add("quit-returned")
        finished.set()
    }
    await waitFor("stop-start:\(p0)", in: rig.timeline)
    // 「返らない」は時間でしか見られない（早く返るなら、この間に返る）。返った後の順序は、下の`precedes`が構造的に固める
    await settle()
    #expect(!finished.isSet, "閉じる仕事が終わるまで、quitは返らない")
    #expect(!rig.timeline.containsEntry(withPrefix: "final:"))
    #expect(rig.timeline.precedes("desired:stopped", "status:stopped"))

    await rig.live.session(p0)?.releaseStop()
    await quit.value

    #expect(rig.timeline.precedes("stop-end:\(p0)", "final:waiting:\(p0)"))
    #expect(rig.timeline.precedes("final:waiting:\(p0)", "quit-returned"))
    // 順番待ちを止めた後は、新しい仕事を受け付けない
    await rig.finalizer.enqueue(.init(prefix: "late", speakers: nil))
    #expect(!rig.timeline.contains("final:waiting:late"))
}

@Test func quitWhileNotRecordingStillShutsDownFinalizer() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }

    await rig.session.handle(.quit)

    await rig.finalizer.enqueue(.init(prefix: "late", speakers: nil))
    #expect(!rig.timeline.contains("final:waiting:late"))
    #expect(!rig.timeline.containsEntry(withPrefix: "desired:"))
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

// MARK: - 9. 確定し直し

@Test func refinalizeRefusedWhileRecordingOrFinishing() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    rig.live.holdStops()
    let refusal = "収録中の収録は確定し直せません"
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.refinalize(prefix: p0, speakers: nil))
    #expect(rig.sink.errorMessages == [refusal], "収録中は断る")

    await rig.session.handle(.stop)
    await waitFor("stop-start:\(p0)", in: rig.timeline)
    await rig.session.handle(.refinalize(prefix: p0, speakers: nil))
    #expect(rig.sink.errorMessages == [refusal, refusal], "閉じる途中も断る")

    await rig.live.session(p0)?.releaseStop()
    await waitFor("final:waiting:\(p0)", in: rig.timeline)
    // 閉じ終えたら断らない（確定の順番待ちへ渡す。ここでは生音声が無いので、そちらの失敗になる）
    await waitUntil {
        await rig.session.handle(.refinalize(prefix: p0, speakers: nil))
        return rig.sink.errorMessages.last != refusal
    }
    #expect(rig.sink.errorMessages.last?.hasPrefix("確定し直せません") == true)
}

// MARK: - prefixの衝突

@Test func sameSecondStartAndRotateGetDistinctPrefixes() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    await rig.session.handle(.start)
    await rig.session.handle(.rotate)
    await waitFor("begin:\(prefix(1))", in: rig.timeline)

    let statuses = rig.timeline.all.filter { $0.hasPrefix("status:rec:") }
    #expect(statuses.count == 2)
    #expect(Set(statuses).count == 2, "同じ秒の開始と区切りは、別のprefixになる")
}

@Test func rotatingTwiceInTheSameSecondNeverReusesAnEarlierPrefix() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    await rig.session.handle(.start)
    await rig.session.handle(.rotate)
    await rig.session.handle(.rotate)
    await waitFor("begin:\(prefix(2))", in: rig.timeline)

    let statuses = rig.timeline.all.filter { $0.hasPrefix("status:rec:") }
    #expect(statuses == [prefix(0), prefix(1), prefix(2)].map { "status:rec:\($0)" })
}

// MARK: - 起動の失敗（実Speechなしで通る経路）

@Test func startWhileRecordingIsRefused() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)

    await rig.session.handle(.start)

    #expect(rig.sink.errorMessages == [ServeMessage.alreadyRecording])
    #expect(rig.live.startAtEndRequests == [false])
}

// MARK: - 実状態の読みの途中に停止が割り込む時

@Test func pollingStatusIsBuiltWhenSentSoAStopInTheMiddleDoesNotLeaveARecordingStatusLast() async throws {
    let rig = Rig()
    defer { rig.cleanUp() }
    let p0 = prefix(0)
    await rig.session.handle(.start)
    await waitFor("begin:\(p0)", in: rig.timeline)
    // 実状態を読めない失敗のlogを送る`await`の間に、停止を割り込ませる
    rig.files.failActualReads()
    let gate = rig.sink.hold(labelPrefix: "log:実状態を読めません")
    let polling = Task { await rig.session.pollCaptureActualOnce() }
    await waitUntil { rig.timeline.containsEntry(withPrefix: "log:実状態を読めません") }

    await rig.session.handle(.stop)
    #expect(rig.timeline.contains("status:stopped"))
    await gate.open()
    await polling.value

    let lastStatus = rig.timeline.all.last { $0.hasPrefix("status:") }
    #expect(lastStatus == "status:stopped", "停止の後に、収録中の古いstatusを送ってはいけない")
}
#endif
