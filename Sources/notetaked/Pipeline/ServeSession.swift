#if canImport(Speech)
import Foundation
import NotetakeCore
import NotetakeEngine

/// serveの制御（コマンド、status、capture-daemonの状態の監視、望む状態とその書き直し、確定の順番待ちへの受け渡し、
/// エラーのkey）を持ち、stdinのコマンドと収録の出来事が競合しないよう1つのactorへ直列化する。
/// 収録ごとのライブ処理（文字起こし、発話の保存、合成）は、収録ごとに作る`LiveRecordingSession`が持つ
@available(macOS 26, iOS 26, *)
actor ServeSession {
    enum SourceOption: String {
        case mic, system, both

        var sources: [(source: Source, owner: (_ configuredOwner: String) -> String)] {
            switch self {
            case .mic:
                return [(.mic, { $0 })]
            case .system:
                return [(.system, { _ in OwnerLabel.remote })]
            case .both:
                return [(.mic, { $0 }), (.system, { _ in OwnerLabel.remote })]
            }
        }
    }

    /// ライブの文字起こしと合成の設定。serveの起動で決まる
    struct LiveConfig: Sendable {
        /// 認識の系統。Dの資材を用意できなければ`.single`
        var mode: DualLiveRecognizer.Mode = .dual
        /// 端末で1つの合成の入口。serveの寿命で1つなので、区切りの後も直前の発話の文脈が続く。
        /// 呼び出し側が必ず渡す（既定で作ると、別のgateと待ち行列ができてしまう）。
        /// modelが無ければ（Apple Intelligenceが無効）全ての発話を`.kept(.unavailable)`にする
        var fusion: FusionService
        /// 合成へ渡す用語集。収録の始めに引く（過去の話者の名前を、次の収録から反映するため）
        var glossary: @Sendable () -> Glossary = { Glossary() }
        /// 収録を閉じる時に、残った合成を待つ上限。応答しないmodelで、停止や区切りが長引かないようにする
        var drainTimeout: Duration = .seconds(5)
    }

    /// 収録中の、ライブ処理と、その出来事をserveの出力へ渡す受け取り
    private struct LiveRun {
        let session: any ServeLiveRecording
        let consumer: Task<Void, Never>
    }

    /// 状態を収録中へ移した収録の、ライブ処理を始めるための材料。前の収録を閉じ終えた後に使う
    private struct PendingLive {
        let lanes: any ServeLiveLanes
        let glossary: Glossary
        let restored: (reconciler: Reconciler, lastSeq: Int)?
        /// serveの再起動で引き継いだ収録
        let resuming: Bool
    }

    private let outputDirectory: URL
    private let owner: String
    private let sourceOption: SourceOption
    private let locale: Locale
    private let control: any ServeEventSink
    private let device: DeviceIdentity
    /// micを固定したい入力機器のUID。nilなら既定の入力を使う
    private let inputDeviceUID: String?
    private let liveConfig: LiveConfig
    private let files: any CaptureStateFiles
    private let liveFactory: any ServeLiveFactory
    /// prefixを作る時刻。テストが、同じ秒の開始と区切りを作るために差し替える
    private let now: @Sendable () -> Date
    /// 実状態を読む繰り返しの間隔。nilなら繰り返しを始めない（テストが`pollCaptureActualOnce()`で1回ずつ回す）
    private let captureWatchInterval: Duration?

    private let archive: SessionArchive
    private let finalizer: FinalizeQueue
    /// 収録中の収録のprefix。収録していなければnil。停止・区切りの指示を受けた時点で、閉じ終える前に外す
    private var currentPrefix: String?
    private var recording = false
    /// 始める前の収録の材料と、始めた収録のライブ処理（prefixごと）
    private var pending: [String: PendingLive] = [:]
    private var runs: [String: LiveRun] = [:]
    /// 停止・区切りを受けて、まだ閉じ終えていない収録。閉じ終えるまで確定し直せない
    private var finishing: Set<String> = []
    /// 収録を閉じる・始める仕事は、同じ`archive`を使うので直列にする
    private let lifecycle = SerialWork()
    /// 閉じた収録の受け取り（収録のprefixごと）。合成の残りを待って届いた結果を渡し終えると外す
    private var closing: [String: Task<Void, Never>] = [:]
    /// 直前に使ったprefix。同じ秒の中で開始と区切りが重なってもprefixが衝突しないよう、開始時刻をずらすのに使う
    private var lastPrefix: String?
    /// serveの寿命で1つ。収録ごとの記憶は`beginRecording`で消す
    private var captureWatcher: CaptureActualWatcher
    /// 望む状態を停止へ書けなかった。書けるまで1秒ごとに書き直す
    private var desiredStopPending = false
    /// 直前に読めなかった実状態の失敗。同じ失敗はlogへ1度だけ出す
    private var lastActualReadError: String?
    private var captureStatuses: [CaptureStatus] = []
    /// capture-daemonが実状態で伝えるmicの入力機器
    private var micInput: InputDevice?
    private var captureWatchTask: Task<Void, Never>?

    /// keyを付けて伝えたエラーと、回復の時に送る`resolved`の判断。keyの対応はCoreの`ServeOperation`が持つ
    private var errors = ServeErrorReporter()

    init(
        outputDirectory: URL, owner: String, sourceOption: SourceOption, locale: Locale,
        control: any ServeEventSink, device: DeviceIdentity, archive: SessionArchive, finalizer: FinalizeQueue,
        inputDeviceUID: String? = nil, liveConfig: LiveConfig, files: any CaptureStateFiles,
        liveFactory: any ServeLiveFactory, now: @escaping @Sendable () -> Date = { Date() },
        captureWatchInterval: Duration? = .seconds(1)
    ) {
        self.outputDirectory = outputDirectory
        self.owner = owner
        self.sourceOption = sourceOption
        self.locale = locale
        self.control = control
        self.device = device
        self.archive = archive
        self.finalizer = finalizer
        self.inputDeviceUID = inputDeviceUID
        self.liveConfig = liveConfig
        self.files = files
        self.liveFactory = liveFactory
        self.now = now
        self.captureWatchInterval = captureWatchInterval
        captureWatcher = CaptureActualWatcher(startedAtMS: Self.ms(now()))
    }

    /// serveが再起動する前から収録が続いていれば、同じ収録を引き継ぐ。収録中かどうかは望む状態のファイルで判断する。
    /// 再起動の間の音声はライブの表示には出ないが、生音声には残る
    func resumeIfRecording() async {
        let desired: CaptureDesiredState?
        do {
            desired = try files.readDesired()
        } catch {
            await fail(.desiredState, "failed to read capture desired state: \(error)")
            return
        }
        await recovered(.desiredState)
        guard let recording = desired?.recording else { return }
        let records: [Record]?
        do {
            // 電源断などで壊れたbyteがあっても、読める行で引き継ぐ。`timed.jsonl`がまだ無ければ（`ServeResume`）nil
            let archive = self.archive
            let prefix = recording.prefix
            let directory = outputDirectory
            records = try await ServeResume.records { try await archive.readRecords(prefix: prefix, in: directory) }
            try restoreSessionInfoIfMissing(sessionDirectory: URL(fileURLWithPath: recording.directory))
        } catch {
            await fail(.startRecording, "failed to resume \(recording.prefix): \(error)")
            await writeDesiredStopped()
            return
        }
        // 収録の記録が無い収録は、まだ何も文字起こしをしていないので、生音声を先頭から読んで新しく始める
        let restored = records.map { Reconciler.restore(from: $0, device: device.id) }
        // 失敗は`prepareRecording`が伝え、望む状態を停止へ戻す。"resumed"のlogは、ライブ処理が始まってから出る
        guard
            let prefix = await prepareRecording(
                prefix: recording.prefix, sessionDirectory: URL(fileURLWithPath: recording.directory),
                startAtEnd: restored != nil, keepingCapture: false, restored: restored, resuming: true)
        else { return }
        await scheduleBegin(prefix: prefix)
    }

    /// 再起動の前に生音声のディレクトリが消えていても、段階2が出力先を辿れるよう`session.json`を書き直す
    private func restoreSessionInfoIfMissing(sessionDirectory: URL) throws {
        guard !files.sessionInfoExists(sessionDirectory: sessionDirectory) else { return }
        try files.writeSessionInfo(
            CaptureSessionInfo(
                outputDirectory: outputDirectory.path, device: device.id, deviceName: device.name, owner: owner),
            sessionDirectory: sessionDirectory)
    }

    func handle(_ command: Command) async {
        switch command {
        case .start:
            await start()
        case .stop:
            await stop()
        case .renameSpeaker(let prefix, let id, let name):
            await editSpeakers(prefix: prefix) { archive, directory, device in
                try await archive.renameSpeaker(prefix: prefix, in: directory, device: device, id: id, name: name)
            }
        case .mergeSpeakers(let prefix, let from, let into):
            await editSpeakers(prefix: prefix) { archive, directory, device in
                try await archive.mergeSpeakers(prefix: prefix, in: directory, device: device, from: from, into: into)
            }
        case .refinalize(let prefix, let speakers):
            await refinalize(prefix: prefix, speakers: speakers)
        case .rotate:
            await rotate()
        case .quit:
            await quit()
        }
    }

    private func fail(_ operation: ServeOperation, _ message: String) async {
        await control.send(errors.failed(operation, message: message))
    }

    private func recovered(_ operation: ServeOperation) async {
        if let event = errors.succeeded(operation) {
            await control.send(event)
        }
    }

    // MARK: - start

    private func start() async {
        guard !recording else {
            await control.send(.error(ServeMessage.alreadyRecording))
            return
        }
        // 成功した時の`.status`は`prepareRecording`が送る
        if let prefix = await startNewRecording(keepingCapture: false) {
            await scheduleBegin(prefix: prefix)
        }
    }

    /// 新しい収録の準備をする。生音声ディレクトリへ`session.json`を書き、望む状態でcapture-daemonへ書き込み先を伝え、
    /// 状態を収録中へ移して`.status`を送る。ライブ処理（出力ファイルへの収録の記録、文字起こしの開始）は、
    /// 前の収録を閉じ終えてから`scheduleBegin`が裏で始める（同じ`archive`を使うため）。
    /// `keepingCapture`は区切りの時だけtrue。取り込みの状態と入力機器を引き継ぎ、表示が途切れないようにする。
    /// 失敗したら、伝えて望む状態を停止へ戻し、nilを返す
    private func startNewRecording(keepingCapture: Bool) async -> String? {
        var date = now()
        // 直前のprefixとの一致だけを見ると、ずらした時刻から実際の時刻へ戻った時（同じ秒の3回目）に、2つ前のprefixを再び使う。
        // 先の収録の`timed.jsonl`と生音声ディレクトリへ重なるので、直前のprefixの時刻より前には戻さない
        if let lastPrefix, let last = SessionStore.date(fromPrefix: lastPrefix, timeZone: .current), date <= last {
            date = last
        }
        while SessionStore.prefix(for: date, timeZone: .current) == lastPrefix {
            date.addTimeInterval(1)
        }
        let prefix = SessionStore.prefix(for: date, timeZone: .current)
        let sessionDirectory = CaptureSessionPaths.sessionDirectory(prefix: prefix)
        do {
            try files.writeSessionInfo(
                CaptureSessionInfo(
                    outputDirectory: outputDirectory.path, device: device.id, deviceName: device.name,
                    owner: owner),
                sessionDirectory: sessionDirectory)
            // 停止の書き直しが、ここで書く収録中を上書きしないよう、書く直前に取り下げる
            desiredStopPending = false
            try files.writeDesired(desiredState(.init(prefix: prefix, directory: sessionDirectory.path)))
            await recovered(.desiredState)
        } catch {
            await fail(.startRecording, "failed to start session: \(error)")
            await writeDesiredStopped()
            return nil
        }
        return await prepareRecording(
            prefix: prefix, sessionDirectory: sessionDirectory, startAtEnd: false, keepingCapture: keepingCapture,
            restored: nil)
    }

    /// sourceごとのlaneを作り、状態を収録中へ移して`.status`を送る。
    /// laneを作るのに失敗したら、伝えて望む状態を停止へ戻し、nilを返す。
    /// `.status`は、ライブ処理の出来事の受け取りより先に送る。後だと、最初の発話の`.utterance`が先に届き、
    /// 画面が新しい収録の始まりを知らないまま、その発話を表示から落とす（受け取りは`scheduleBegin`の後に始まる）
    private func prepareRecording(
        prefix: String, sessionDirectory: URL, startAtEnd: Bool, keepingCapture: Bool,
        restored: (reconciler: Reconciler, lastSeq: Int)?, resuming: Bool = false
    ) async -> String? {
        let glossary = liveConfig.glossary()
        let lanes: any ServeLiveLanes
        do {
            lanes = try await liveFactory.makeLanes(
                sessionDirectory: sessionDirectory, startAtEnd: startAtEnd, glossary: glossary)
        } catch {
            await fail(.startRecording, "failed to start live transcription: \(error)")
            await writeDesiredStopped()
            return nil
        }
        pending[prefix] = PendingLive(lanes: lanes, glossary: glossary, restored: restored, resuming: resuming)
        currentPrefix = prefix
        recording = true
        lastPrefix = prefix
        if !keepingCapture {
            captureStatuses = []
            micInput = nil
        }
        captureWatcher.beginRecording(keepingSnapshot: keepingCapture)
        await control.send(.status(statusEvent()))
        ensureCaptureWatch()
        return prefix
    }

    /// ライブ処理を始める仕事を、前の収録を閉じ終えた後に行うよう登録する。
    /// 閉じ終える前に始めると、同じ`archive`の`current`を取り違える。lane（生音声を先頭から読む）は
    /// 始めるのが遅れても、音声を取りこぼさない
    private func scheduleBegin(prefix: String) async {
        await lifecycle.enqueue { [weak self] in await self?.beginLive(prefix: prefix) }
    }

    private func beginLive(prefix: String) async {
        guard let material = pending.removeValue(forKey: prefix) else { return }
        do {
            let session = try material.lanes.makeSession(prefix: prefix, glossary: material.glossary)
            if let restored = material.restored {
                try await session.restore(reconciler: restored.reconciler, seq: restored.lastSeq)
            }
            try await session.begin()
            runs[prefix] = startConsuming(session, prefix: prefix)
        } catch {
            await fail(.startRecording, "failed to start live transcription: \(error)")
            // まだこの収録が収録中なら、始められなかったので戻す。止める指示が先に来ていれば、望む状態は書き直し済み
            if currentPrefix == prefix {
                currentPrefix = nil
                recording = false
                captureStatuses = []
                micInput = nil
                await writeDesiredStopped()
                await control.send(.status(statusEvent()))
            }
            return
        }
        if material.restored == nil {
            await recovered(.appendLive)
        }
        if material.resuming {
            await control.send(.log("resumed \(prefix)"))
        }
        await recovered(.startRecording)
        for (source, _) in sourceOption.sources {
            await recovered(.liveTranscription(source))
        }
    }

    // MARK: - ライブ処理の出来事

    private func startConsuming(_ session: any ServeLiveRecording, prefix: String) -> LiveRun {
        let events = session.events
        let consumer = Task { [weak self] in
            for await event in events {
                await self?.handle(event, prefix: prefix)
            }
            await self?.finishedConsuming(prefix: prefix)
        }
        return LiveRun(session: session, consumer: consumer)
    }

    private func handle(_ event: LiveRecordingEvent, prefix: String) async {
        switch ServeLiveBridge.action(for: event, prefix: prefix, currentPrefix: currentPrefix) {
        case .send(let event):
            await control.send(event)
        case .fail(let operation, let message):
            await fail(operation, message)
        case .recovered(let operation):
            await recovered(operation)
        case nil:
            break
        }
    }

    private func finishedConsuming(prefix: String) {
        closing[prefix] = nil
    }

    // MARK: - capture-daemon

    private func desiredState(_ recording: CaptureDesiredState.Recording?) -> CaptureDesiredState {
        CaptureDesiredState(
            recording: recording, sources: sourceOption.sources.map(\.source), pinnedInputUID: inputDeviceUID)
    }

    /// capture-daemonへ取り込みを止めるよう伝える
    /// 書けなければ、書けるまで実状態を読む繰り返しで書き直す
    private func writeDesiredStopped() async {
        do {
            try files.writeDesired(desiredState(nil))
            desiredStopPending = false
            await recovered(.desiredState)
        } catch {
            desiredStopPending = true
            ensureCaptureWatch()
            await fail(.desiredState, "failed to write capture desired state: \(error)")
        }
    }

    private func retryDesiredStopped() async {
        do {
            try files.writeDesired(desiredState(nil))
            desiredStopPending = false
            await recovered(.desiredState)
            await control.send(.log("capture desired stateを停止へ書き直しました"))
        } catch {
            // 失敗は書いた時に伝えてある。書けるまで1秒ごとに続ける
        }
    }

    /// 実状態を1秒ごとに読む処理を、まだ動いていなければ始める。
    /// actorの`init`ではselfを捕まえるTaskを作れないため、最初の収録で始める
    private func ensureCaptureWatch() {
        guard captureWatchTask == nil, let interval = captureWatchInterval else { return }
        captureWatchTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.pollCaptureActual()
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// 実状態を読む繰り返しの1回分。テストが1回ずつ回す
    func pollCaptureActualOnce() async {
        await pollCaptureActual()
    }

    private func pollCaptureActual() async {
        guard recording, let prefix = currentPrefix else {
            if desiredStopPending {
                await retryDesiredStopped()
            }
            return
        }
        let actual: CaptureActualState?
        do {
            actual = try files.readActual()
            lastActualReadError = nil
        } catch {
            // 解釈できない実状態は、capture-daemonが応答していない時と同じに扱う。原因は1度だけlogへ出す
            actual = nil
            let message = "実状態を読めません: \(error)"
            if message != lastActualReadError {
                lastActualReadError = message
                await control.send(.log(message))
            }
        }
        let changes = captureWatcher.observe(
            actual, prefix: prefix, sources: sourceOption.sources.map(\.source), nowMS: Self.ms(now()))
        if let snapshot = changes.snapshot {
            captureStatuses = snapshot.statuses
            micInput = snapshot.micInput
            await control.send(.status(statusEvent()))
        }
        if changes.inputReset {
            await control.send(.inputReset)
        }
        for notice in changes.notices {
            await control.send(.error(notice))
        }
    }

    private func statusEvent() -> StatusEvent {
        guard recording, let currentPrefix else {
            return StatusEvent(recording: false, sources: [], outputDirectory: outputDirectory.path)
        }
        return StatusEvent(
            recording: true, prefix: currentPrefix, sources: sourceOption.sources.map(\.source),
            inputName: micInput?.name, inputSpatial: micInput?.spatial, outputDirectory: outputDirectory.path,
            capture: captureStatuses.isEmpty ? nil : captureStatuses)
    }

    // MARK: - 確定済みの収録の話者

    private func editSpeakers(
        prefix: String,
        change: (SessionArchive, URL, String) async throws -> FinalizedEvent
    ) async {
        do {
            let event = try await change(archive, outputDirectory, device.id)
            await control.send(.finalized(event))
            await finalizer.reportRecovery(event.prefix)
        } catch let error as SessionArchiveError {
            await control.send(.error(Self.message(for: error)))
        } catch {
            await control.send(.error("\(prefix): 話者を変えられません: \(error)"))
        }
    }

    private static func message(for error: SessionArchiveError) -> String {
        switch error {
        case .recording:
            return "収録中の話者は変えられません"
        case .notFinalized:
            return "確定済みの収録ではありません"
        case .missingTimed(let prefix):
            return "\(prefix)の記録が見つかりません"
        case .unknownSpeaker(let id):
            return "話者\(id)が見つかりません"
        }
    }

    private func refinalize(prefix: String, speakers: Int?) async {
        guard prefix != currentPrefix, !finishing.contains(prefix) else {
            await control.send(.error("収録中の収録は確定し直せません"))
            return
        }
        await finalizer.refinalize(prefix: prefix, speakers: speakers)
    }

    /// 起動時に、確定していない収録を確定の順番待ちへ入れる
    func recoverFinalizations() async {
        let scanned = FinalizeRecovery.scan()
        for error in scanned.errors {
            await control.send(.log("確定していない収録を調べられません: \(error)"))
        }
        await finalizer.recover(
            actions: FinalizeRecovery.actions(
                facts: scanned.facts, recordingPrefix: currentPrefix, modelAvailable: await finalizer.fusionAvailable()),
            gaveUp: FinalizeRecovery.gaveUp(facts: scanned.facts, recordingPrefix: currentPrefix))
    }

    // MARK: - stop

    private func stop() async {
        guard recording, let prefix = currentPrefix else {
            await control.send(.error(ServeMessage.notRecording))
            return
        }
        // 取り込みを止める指示と`.status`は、文字起こしの出し切りを待たずに先に出す。
        // 待つと、停止を押した後もcapture-daemonが取り込み続け、収録中の表示が残る
        currentPrefix = nil
        recording = false
        captureStatuses = []
        micInput = nil
        await writeDesiredStopped()
        await control.send(.status(statusEvent()))
        await scheduleClose(prefix: prefix)
    }

    /// ライブ処理を閉じる仕事を登録する。文字起こしの残りを出し切り、`session_end`を足し、ここまでの発話で`final.md`を書く。
    /// 合成の残りは待たない。残りはライブ処理が裏で上限まで待ち、届いた分を閉じた収録へ足す
    /// （受け取りは、それを渡し終えるまで`closing`に残る）。閉じ終えたら確定の順番待ちへ入れる
    private func scheduleClose(prefix: String) async {
        finishing.insert(prefix)
        await lifecycle.enqueue { [weak self] in await self?.closeLive(prefix: prefix) }
    }

    private func closeLive(prefix: String) async {
        defer { finishing.remove(prefix) }
        // 始められなかった収録は、閉じるものが無い
        guard let run = runs.removeValue(forKey: prefix) else { return }
        closing[prefix] = run.consumer
        // 収録を閉じる時の失敗は、確定の順番待ちへ入れる前に伝える（確定が先に終わっても、後から失敗で上書きされない）
        if let failure = await run.session.stop() {
            await finalizer.reportFailure(prefix, failure.message)
        }
        // 終えた収録のprocessの失敗は、収録とともに意味を失う。残すと、直す手段の無い表示が続く
        for operation in ServeOperation.clearedWhenRecordingStops(sources: sourceOption.sources.map(\.source)) {
            await recovered(operation)
        }
        await finalizer.enqueue(.init(prefix: prefix, speakers: nil))
    }

    // MARK: - rotate

    /// 取り込みを止めずに新しい収録へ切り替える。望む状態の書き換えで、capture-daemonは書き込み先だけを切り替える。
    /// 中間の`recording:false`のstatusは出さない。旧収録を閉じる仕事は、新しい収録の取り込みと`.status`の後に裏で行う
    private func rotate() async {
        guard recording, let oldPrefix = currentPrefix else {
            await control.send(.error(ServeMessage.notRecording))
            return
        }
        currentPrefix = nil
        recording = false
        let newPrefix = await startNewRecording(keepingCapture: true)
        // 旧収録を閉じるのが先（新しい収録のライブ処理は、その後に始まる）。失敗しても、旧収録は必ず閉じて確定へ回す
        await scheduleClose(prefix: oldPrefix)
        if let newPrefix {
            await scheduleBegin(prefix: newPrefix)
            await control.send(.log("rotated \(oldPrefix) -> \(newPrefix)"))
        } else {
            captureStatuses = []
            micInput = nil
            await control.send(.status(statusEvent()))
        }
    }

    // MARK: - quit

    private func quit() async {
        captureWatchTask?.cancel()
        if recording {
            await stop()
        }
        // 裏の閉じる仕事と、閉じた収録の合成の待ち（上限がある）が終わるのを待ってから止める
        await lifecycle.waitUntilIdle()
        for task in Array(closing.values) {
            await task.value
        }
        await finalizer.shutdown()
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
#endif
