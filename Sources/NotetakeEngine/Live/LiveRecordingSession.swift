import Foundation
import NotetakeCore

public enum LiveRecordingSessionError: Error, Equatable {
    case notIdle
    case noLanes
    case duplicateSource(Source)
}

/// 1回の収録のライブ処理。1つ以上の`SourceLane`（source単位の認識・時刻・入力）を束ね、
/// 収録の記録（`session` / `device` / 各lane共通のseqの`segment` / `session_end`、`session.json`）、
/// 発話の統合（`Reconciler`）、合成（L2）の提出と結果の反映、閉じる時の待ちと閉じた後に遅れて届いた結果を持つ。
/// iPhoneのmic収録とWatch収録は、別のインスタンス（lane 1本）を同時に動かせる。
/// 合成の待ち行列は`FusionService`を他の収録と共有する。
///
/// 収録の記録の書き込み先（`SessionArchive`）は注入する。1収録に1つで、閉じた後に遅れて届く合成の結果も、
/// 閉じた収録の`timed.jsonl`へここから足す。
///
/// laneの出来事は1本の列に集め、1つの受け取りで順に処理する。lane同士の`segment`のseqは単調で重ならず、
/// 同じlaneの確定の保存は、その発話の合成の入力より先に終わる
public actor LiveRecordingSession {
    public struct Configuration: Sendable {
        public var prefix: String
        /// `<prefix>.timed.jsonl`・`.live.txt`を書く先（iPhoneでは`Documents`）
        public var outputDirectory: URL
        /// `session.json`を書く先。nilなら書かない
        public var sessionInfoDirectory: URL?
        public var platform: Platform
        public var deviceID: String
        public var deviceName: String
        public var owner: String
        public var glossary: Glossary
        /// 閉じる操作（`stop()`）の開始から、残った合成を待ち終えるまでの上限。laneの出し切りに使った時間も含む。
        /// 応答しないmodelで`settled()`が長引かないようにする
        public var drainTimeout: Duration
        /// ライブの合成（L2）をするか。`false`の時は確定（L1）のまま閉じる。
        /// iPhone・Watchは速報S 1本でsecondaryが空なので、合成しても文は直らず、`stop()`後の待ちと端末の負荷だけが増える。
        /// 合成の台帳（`fusion.register`）にも載せない。結果の来ない文を、結果待ちとして残さないため
        public var liveFusion: Bool
        /// `session`の`started`にする時刻。nilなら`begin()`の時刻。prefixが収録の開始時刻なので、
        /// 閉じる前の収録の後始末を待って`begin()`が遅れても、prefixと食い違わせない時に渡す
        public var startedAt: Date?
        public var now: @Sendable () -> Date

        public init(
            prefix: String, outputDirectory: URL, sessionInfoDirectory: URL? = nil, platform: Platform = .ios,
            deviceID: String, deviceName: String, owner: String, glossary: Glossary = Glossary(),
            drainTimeout: Duration = .seconds(5), liveFusion: Bool = true, startedAt: Date? = nil,
            now: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.prefix = prefix
            self.outputDirectory = outputDirectory
            self.sessionInfoDirectory = sessionInfoDirectory
            self.platform = platform
            self.deviceID = deviceID
            self.deviceName = deviceName
            self.owner = owner
            self.glossary = glossary
            self.drainTimeout = drainTimeout
            self.liveFusion = liveFusion
            self.startedAt = startedAt
            self.now = now
        }
    }

    private enum Phase {
        case idle
        case recording
        case stopping
        case closed
    }

    public nonisolated let prefix: String
    public nonisolated let events: AsyncStream<LiveRecordingEvent>

    private let configuration: Configuration
    private let lanes: [SourceLane]
    private let archive: SessionArchive
    private let fusionService: FusionService
    private let continuation: AsyncStream<LiveRecordingEvent>.Continuation
    private let inbox: AsyncStream<(source: Source, event: SourceLane.Event)>
    private let inboxContinuation: AsyncStream<(source: Source, event: SourceLane.Event)>.Continuation

    private var phase = Phase.idle
    /// 落ちた後に引き継ぐ収録。`session` / `device`は書き込み済みなので足さない
    private var resumed = false
    private var reconciler = Reconciler()
    /// 合成の結果を待っている発話の台帳。収録ごとに持つので、閉じる途中の収録同士で混ざらない
    private var fusion = LiveFusion()
    private var seq = 0
    /// 合成へ出して、結果の反映がまだ終わっていない発話
    private var waiting: Set<UUID> = []
    /// `error`で伝えて、まだ`recovered`を伝えていない操作
    private var failing: Set<LiveOperation> = []
    private var revisionWriteFault: (@Sendable () throws -> Void)?
    private var consumer: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?

    /// - Parameter lanes: 1本以上。sourceは重ねない
    public init(
        configuration: Configuration, lanes: [SourceLane], archive: SessionArchive, fusion: FusionService
    ) throws {
        guard !lanes.isEmpty else { throw LiveRecordingSessionError.noLanes }
        var seen: Set<Source> = []
        for lane in lanes where !seen.insert(lane.source).inserted {
            throw LiveRecordingSessionError.duplicateSource(lane.source)
        }
        self.configuration = configuration
        self.prefix = configuration.prefix
        self.lanes = lanes
        self.archive = archive
        self.fusionService = fusion
        (events, continuation) = AsyncStream.makeStream()
        (inbox, inboxContinuation) = AsyncStream.makeStream()
    }

    /// 落ちる前から続いている収録を引き継ぐ。`begin()`の前に呼ぶ。`begin()`は`session` / `device`を書かず
    /// （もう書いてある）、発話の統合とseqは渡された続きから始まる
    public func restore(reconciler: Reconciler, seq: Int) throws {
        guard phase == .idle else { throw LiveRecordingSessionError.notIdle }
        resumed = true
        self.reconciler = reconciler
        self.seq = seq
    }

    /// 収録を始める。出力ファイルへ収録の記録を書き、各laneの入力を開き、文字起こしを始める。
    /// 失敗したら書きかけの収録を閉じて投げる（`events`も閉じる）。
    /// `archive`は他の収録と共有してよいが、同時に2つの収録を開かない（先の収録の`stop()`を終えてから、次の`begin()`）
    public func begin() async throws {
        guard phase == .idle else { throw LiveRecordingSessionError.notIdle }
        let configuration = self.configuration
        let startedMS = Self.ms(configuration.startedAt ?? configuration.now())
        await archive.begin(prefix: configuration.prefix, in: configuration.outputDirectory, livePlatform: configuration.platform)
        do {
            try FileManager.default.createDirectory(at: configuration.outputDirectory, withIntermediateDirectories: true)
            if !resumed {
                try await archive.appendLive(
                    .session(SessionRecord(id: configuration.prefix, started: startedMS, owner: configuration.owner)))
                try await archive.appendLive(
                    .device(
                        DeviceRecord(
                            device: configuration.deviceID, deviceName: configuration.deviceName,
                            owner: configuration.owner, platform: configuration.platform, offsetMS: 0)))
            }
            for lane in lanes { try await lane.open() }
            // 収録後の確定（L3）と、落ちた後の続きが、出力先と端末・ownerを辿るための記録（Macのserveが書く`session.json`と同じ）
            if let directory = configuration.sessionInfoDirectory, !resumed {
                try JSONFile.write(
                    CaptureSessionInfo(
                        outputDirectory: configuration.outputDirectory.path, device: configuration.deviceID,
                        deviceName: configuration.deviceName, owner: configuration.owner,
                        platform: configuration.platform),
                    to: CaptureSessionPaths.sessionInfoURL(sessionDirectory: directory))
            }
            let inbox = self.inbox
            consumer = Task {
                for await (source, event) in inbox { await self.handle(event, source: source) }
            }
            for lane in lanes {
                let source = lane.source
                let inboxContinuation = self.inboxContinuation
                try await lane.start { inboxContinuation.yield((source, $0)) }
            }
            phase = .recording
        } catch {
            for lane in lanes { await lane.abort() }
            inboxContinuation.finish()
            await consumer?.value
            consumer = nil
            await archive.abandonCurrent()
            phase = .closed
            continuation.finish()
            throw error
        }
    }

    // MARK: - laneへの入力

    /// 16kHz monoのsampleを、そのlaneの生音声へ書き、文字起こしへ流す。`source`がnilなら、laneが1本の収録のその1本。
    /// 生音声の先頭sampleの番号を返す。書けなかった音声は文字起こしへも流さず、nilを返す。呼び出しは逐次にする
    @discardableResult
    public func feed(samples: [Float], bufferStartMS: Int64, source: Source? = nil) async -> Int64? {
        await lane(source)?.feed(samples: samples, bufferStartMS: bufferStartMS)
    }

    /// 生音声の今の位置。まとまり（Watchの小片など）を書く前に控える
    public func checkpoint(source: Source? = nil) async -> RawAudioCheckpoint? {
        await lane(source)?.checkpoint()
    }

    /// `checkpoint`より後に書いた生音声を捨てて戻す
    public func rollback(to checkpoint: RawAudioCheckpoint, source: Source? = nil) async {
        await lane(source)?.rollback(to: checkpoint)
    }

    /// 入力機器の変更。次に書く音声から、以後の発話の入力機器にする
    public func noteInput(_ device: InputDevice, source: Source? = nil) async {
        await lane(source)?.noteInput(device)
    }

    /// 生音声のmetaへ方位の行を足す。`sample`は`feed`が返した番号から数える
    public func noteDirection(sample: Int64, endSample: Int64, direction: Direction, source: Source? = nil) async {
        await lane(source)?.noteDirection(sample: sample, endSample: endSample, direction: direction)
    }

    func setWriteFault(_ fault: (@Sendable () throws -> Void)?, source: Source? = nil) async {
        await lane(source)?.setWriteFault(fault)
    }

    func setRollbackFault(_ fault: (@Sendable () throws -> Void)?, source: Source? = nil) async {
        await lane(source)?.setRollbackFault(fault)
    }

    /// テストが、収録中の合成の結果の書き込みの失敗を起こすための差し込み口
    func setRevisionWriteFault(_ fault: (@Sendable () throws -> Void)?) {
        revisionWriteFault = fault
    }

    /// nilは、laneが1本の収録のその1本。複数あるのに指さない呼び出しは、音声を黙って捨てることになるので止める
    private func lane(_ source: Source?) -> SourceLane? {
        guard let source else {
            precondition(lanes.count == 1, "laneが複数ある収録の入力には、sourceを指す")
            return lanes[0]
        }
        return lanes.first { $0.source == source }
    }

    // MARK: - 終わり

    /// 収録を閉じる。各laneの文字起こしの残りを出し切って`session_end`を1度だけ書き、その時点の発話で`final.md`を書く。
    /// 合成の残りは待たない（止める操作の応答を遅らせないため）。残りは裏で上限まで待ち、届いた分を閉じた収録へ足す
    /// （待ち終えるのは`settled()`）。2回目以降は何もしない。
    /// `session_end`・`final.md`を書けなければ、その失敗を返す（`events`へも`.error`で流す）
    @discardableResult
    public func stop() async -> LiveFailure? {
        guard phase == .recording else { return nil }
        phase = .stopping
        let deadline = ContinuousClock.now.advanced(by: configuration.drainTimeout)
        await withTaskGroup(of: Void.self) { group in
            for lane in lanes { group.addTask { await lane.stop() } }
        }
        // laneが出した確定を、`session_end`より先に全て書く
        inboxContinuation.finish()
        await consumer?.value
        consumer = nil
        // 閉じた後の状態へ先に移す。`endCurrent`の待ちの間に届く結果が、書けない収録中の入口へ入らないようにする
        phase = .closed
        var endFailure: LiveFailure?
        do {
            try await archive.endCurrent(endedMS: Self.ms(configuration.now()))
        } catch {
            let failure = LiveFailure(operation: .endRecording, message: "収録の終了を書けません: \(error)")
            fail(failure.operation, failure.message)
            endFailure = failure
        }
        drainTask = Task { await self.drainFusion(until: deadline) }
        return endFailure
    }

    /// 開始した収録を、`session_end`を書かずに打ち切る（アプリの終了など）。以後`events`は閉じる
    public func abort() async {
        guard phase == .recording || phase == .stopping else { return }
        phase = .closed
        for lane in lanes { await lane.abort() }
        inboxContinuation.finish()
        await consumer?.value
        consumer = nil
        await archive.abandonCurrent()
        await fusionService.forget(waiting)
        waiting = []
        continuation.finish()
    }

    /// `stop()`の後、合成の残りを待ち終えて`events`が閉じるまで待つ。`stop()`の前に呼んでも待たない
    public func settled() async {
        await drainTask?.value
    }

    // MARK: - laneの出来事

    private func handle(_ event: SourceLane.Event, source: Source) async {
        switch event {
        case .volatile(let text):
            continuation.yield(.volatile(source: source, text: text))
        case .l1(let piece):
            await accept(piece, source: source)
        case .candidatesReady(let id, let primary, let secondaries):
            guard configuration.liveFusion else { break }
            await submitFusion(id: id, primary: primary, secondaries: secondaries, source: source)
        case .log(let message):
            continuation.yield(.log(message))
        case .failure(let failure):
            fail(failure.operation, failure.message)
        case .recovered(let operation):
            succeeded(operation)
        }
    }

    private func accept(_ piece: SourceLane.Piece, source: Source) async {
        succeeded(.transcription(source))
        seq += 1
        let segment = Segment(
            id: piece.id, session: configuration.prefix, seq: seq, device: configuration.deviceID,
            deviceName: configuration.deviceName, owner: lane(source)?.owner ?? configuration.owner,
            platform: configuration.platform,
            source: source, input: piece.input, start: piece.startMS, end: piece.endMS, text: piece.text,
            confidence: piece.confidence, levelDBFS: piece.levelDBFS, direction: piece.direction, clockOffsetMS: 0,
            receivedAt: Self.ms(configuration.now()), runs: piece.runs.isEmpty ? nil : piece.runs)
        do {
            try await archive.appendLive(.segment(segment))
        } catch {
            fail(.appendLive, "発話を保存できません: \(error)")
            return
        }
        succeeded(.appendLive)
        succeeded(.fusionWrite)
        if configuration.liveFusion { fusion.register(id: piece.id, l1Text: piece.text) }
        for utterance in reconciler.apply(.segment(segment)) {
            continuation.yield(.utterance(utterance))
        }
    }

    private func fail(_ operation: LiveOperation, _ message: String) {
        failing.insert(operation)
        continuation.yield(.error(LiveFailure(operation: operation, message: message)))
    }

    private func succeeded(_ operation: LiveOperation) {
        if failing.remove(operation) != nil { continuation.yield(.recovered(operation)) }
    }

    // MARK: - 合成

    private func submitFusion(id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate], source: Source) async {
        // 確定を保存できなかった発話は、合成しても書き込み先が無い
        guard fusion.isWaiting(id: id) else { return }
        let request = FusionRequest(primary: primary, secondaries: secondaries, glossary: configuration.glossary.all)
        let priority = lane(source)?.priority ?? .watch
        waiting.insert(id)
        await fusionService.submit(id: id, request: request, priority: priority) { [weak self] outcome in
            await self?.handleFusion(id: id, outcome: outcome)
        }
    }

    /// 結果の書き込みが終わってから待ちから外す。先に外すと、閉じた収録へ書き終える前に待ち終えて`events`を閉じてしまう
    private func handleFusion(id: UUID, outcome: FusionOutcome) async {
        await applyFusion(id: id, outcome: outcome)
        waiting.remove(id)
    }

    /// 同じidのsegへのL2の改訂として書き、文が変わったら同じidの発話を送り直す。
    /// 収録を閉じた後に届いた結果は、閉じた収録の`timed.jsonl`へ足して`final.md`を書き直す
    private func applyFusion(id: UUID, outcome: FusionOutcome) async {
        guard let revision = fusion.revision(id: id, outcome: outcome) else { return }
        do {
            if phase == .closed {
                try await archive.applyRevisions([revision], prefix: configuration.prefix, in: configuration.outputDirectory)
            } else {
                do {
                    try revisionWriteFault?()
                    try await archive.appendLive(.revision(revision))
                    // 収録中の書き込みの成功。`appendLive`の失敗も、この成功で戻る（Macは同じ書き込み先のkeyで伝える）
                    succeeded(.fusionWrite)
                    succeeded(.appendLive)
                } catch SessionArchiveError.recording {
                    // 待つ間に収録が閉じた
                    try await archive.applyRevisions(
                        [revision], prefix: configuration.prefix, in: configuration.outputDirectory)
                }
            }
        } catch {
            if phase == .closed {
                continuation.yield(.log("合成の結果を書けません（L1のまま）: \(error)"))
            } else {
                fail(.fusionWrite, "合成の結果を書けません（L1のまま）: \(error)")
            }
            return
        }
        if let utterance = fusion.applied(revision, to: &reconciler) {
            continuation.yield(.utterance(utterance))
        }
    }

    /// 合成の残りを期限まで待つ。期限を過ぎたら取り下げる（残りはL1のまま。収録後の確定（L3）が合成し直す）
    private func drainFusion(until deadline: ContinuousClock.Instant) async {
        while !waiting.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        if !waiting.isEmpty {
            await fusionService.forget(waiting)
            waiting = []
            continuation.yield(.log("\(configuration.prefix): ライブの合成が間に合わなかったため、残りはL1のまま閉じます"))
        }
        continuation.finish()
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
