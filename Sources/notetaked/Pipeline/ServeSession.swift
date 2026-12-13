#if canImport(Speech)
import Foundation
import NotetakeCore
import NotetakeEngine

/// serveの制御（コマンド、収録の開始・停止・区切り・終了の順序、確定の順番待ちへの受け渡し、エラーのkey）を持ち、
/// stdinのコマンドと収録の出来事が競合しないよう1つのactorへ直列化する。
/// capture-daemonとの状態ファイルは`CaptureStateLink`、確定済みの収録へのコマンドは`FinalizedRecordingCommands`、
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
    private let sourceOption: SourceOption
    private let control: any ServeEventSink
    private let device: DeviceIdentity
    /// 合成へ渡す用語集。収録の始めに引く（過去の話者の名前を、次の収録から反映するため）
    private let glossary: @Sendable () -> Glossary
    private let liveFactory: any ServeLiveFactory
    /// prefixを作る時刻。テストが、同じ秒の開始と区切りを作るために差し替える
    private let now: @Sendable () -> Date
    /// 実状態を読む繰り返しの間隔。nilなら繰り返しを始めない（テストが`pollCaptureActualOnce()`で1回ずつ回す）
    private let captureWatchInterval: Duration?

    private let archive: SessionArchive
    private let finalizer: FinalizeQueue
    private let finalized: FinalizedRecordingCommands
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
    private var link: CaptureStateLink
    private var captureWatchTask: Task<Void, Never>?

    /// keyを付けて伝えたエラーと、回復の時に送る`resolved`の判断。keyの対応はCoreの`ServeOperation`が持つ
    private var errors = ServeErrorReporter()

    init(
        outputDirectory: URL, owner: String, sourceOption: SourceOption,
        control: any ServeEventSink, device: DeviceIdentity, archive: SessionArchive, finalizer: FinalizeQueue,
        inputDeviceUID: String? = nil, glossary: @escaping @Sendable () -> Glossary = { Glossary() },
        files: any CaptureStateFiles, liveFactory: any ServeLiveFactory, now: @escaping @Sendable () -> Date = { Date() },
        captureWatchInterval: Duration? = .seconds(1)
    ) {
        self.outputDirectory = outputDirectory
        self.sourceOption = sourceOption
        self.control = control
        self.device = device
        self.archive = archive
        self.finalizer = finalizer
        self.glossary = glossary
        self.liveFactory = liveFactory
        self.now = now
        self.captureWatchInterval = captureWatchInterval
        finalized = FinalizedRecordingCommands(
            archive: archive, finalizer: finalizer, control: control, outputDirectory: outputDirectory,
            deviceID: device.id)
        link = CaptureStateLink(
            files: files, sources: sourceOption.sources.map(\.source), inputDeviceUID: inputDeviceUID,
            outputDirectory: outputDirectory, device: device, owner: owner, now: now)
    }

    /// serveが再起動する前から収録が続いていれば、同じ収録を引き継ぐ。収録中かどうかは望む状態のファイルで判断する。
    /// 再起動の間の音声はライブの表示には出ないが、生音声には残る
    func resumeIfRecording() async {
        let desired: CaptureDesiredState?
        do {
            desired = try link.readDesired()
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
            try link.restoreSessionInfoIfMissing(sessionDirectory: URL(fileURLWithPath: recording.directory))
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

    func handle(_ command: Command) async {
        switch command {
        case .start:
            await start()
        case .stop:
            await stop()
        case .renameSpeaker(let prefix, let id, let name):
            await finalized.renameSpeaker(prefix: prefix, id: id, name: name)
        case .mergeSpeakers(let prefix, let from, let into):
            await finalized.mergeSpeakers(prefix: prefix, from: from, into: into)
        case .refinalize(let prefix, let speakers):
            await finalized.refinalize(
                prefix: prefix, speakers: speakers, currentPrefix: currentPrefix, finishing: finishing)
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

    private func report(_ operation: ServeOperation, failure: String?) async {
        if let failure {
            await fail(operation, failure)
        } else {
            await recovered(operation)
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
            try link.writeRecording(prefix: prefix, sessionDirectory: sessionDirectory)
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
        let terms = glossary()
        let lanes: any ServeLiveLanes
        do {
            lanes = try await liveFactory.makeLanes(
                sessionDirectory: sessionDirectory, startAtEnd: startAtEnd, glossary: terms)
        } catch {
            await fail(.startRecording, "failed to start live transcription: \(error)")
            await writeDesiredStopped()
            return nil
        }
        pending[prefix] = PendingLive(lanes: lanes, glossary: terms, restored: restored, resuming: resuming)
        currentPrefix = prefix
        recording = true
        lastPrefix = prefix
        link.startWatching(keepingCapture: keepingCapture)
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
                link.clearSnapshot()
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

    /// capture-daemonへ取り込みを止めるよう伝える。
    /// 書けなければ、書けるまで実状態を読む繰り返しで書き直す
    private func writeDesiredStopped() async {
        let failure = link.writeStopped()
        if failure != nil {
            ensureCaptureWatch()
        }
        await report(.desiredState, failure: failure)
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
        let polled = link.poll(recordingPrefix: activePrefix)
        if polled.stopRewritten {
            await recovered(.desiredState)
        }
        if let log = polled.log {
            await control.send(.log(log))
        }
        if polled.statusChanged {
            await control.send(.status(statusEvent()))
        }
        if polled.inputReset {
            await control.send(.inputReset)
        }
        for notice in polled.notices {
            await control.send(.error(notice))
        }
    }

    private var activePrefix: String? {
        recording ? currentPrefix : nil
    }

    private func statusEvent() -> StatusEvent {
        link.statusEvent(recordingPrefix: activePrefix)
    }

    /// 起動時に、確定していない収録を確定の順番待ちへ入れる
    func recoverFinalizations() async {
        await finalized.recoverFinalizations(recordingPrefix: currentPrefix)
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
        link.clearSnapshot()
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
            link.clearSnapshot()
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
}
#endif
