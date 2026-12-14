import AppKit
import Foundation
import NotetakeCore

/// メニューバーアプリ全体の状態と、daemonプロセスのsupervision（起動・再起動・設定反映）を担う。
/// 収録中は「自動で区切る」タイマー（`rotationIntervalHours`）も管理し、期限が来ると`rotate`を送る。
@MainActor
@Observable
final class AppModel {
    private let settingsStore = AppSettingsStore()
    /// serveの起動・再起動・見張り。状態（`daemonRunning`など）は読み取り専用で転送する
    private let serve = ServeSupervisor()
    private let rotation = RotationScheduler()
    /// エラーの集まりと、その期限切れ・昇格・ログイン項目の確認
    let errors = AppErrorModel()
    /// 音量・蓋・daemonの更新時刻と、それを読む仕組み
    let indicator = LiveIndicatorModel()
    /// 発話の一覧と暫定文。暫定文だけが変わる時は一覧を描き直させない
    let display = LiveDisplayModel()
    /// 設定の用語集の読み書きと、その失敗の表示
    let glossary = GlossaryModel()
    /// 直前に完了した収録の整形（対象のprefixと、子processの実行中かどうか）
    let polish = PolishModel()

    var outputDirectory: URL? {
        didSet { settingsStore.save(outputDirectory: outputDirectory) }
    }

    var ownerName: String {
        didSet { settingsStore.save(ownerName: ownerName) }
    }

    /// 固定したい入力デバイスのUID。nil=内蔵マイク。daemonの起動引数（`--input-device`）には
    /// 常に乗る（nilなら内蔵マイクのUID）。固定先の切断（`.inputReset`）でもnilへ戻る
    var preferredInputDeviceUID: String? {
        didSet {
            settingsStore.save(preferredInputDeviceUID: preferredInputDeviceUID)
            updateMicMonitor()
        }
    }

    /// ライブwindowが表示されているか。`LivePanelView`の出現・消滅から更新する
    var livePanelVisible = false {
        didSet {
            updateMicMonitor()
            indicator.setEnvironmentRefresh(active: livePanelVisible)
        }
    }

    var rotationIntervalHours: Double {
        didSet {
            settingsStore.save(rotationIntervalHours: rotationIntervalHours)
            scheduleRotation()
        }
    }

    var daemonRunning: Bool { serve.daemonRunning }
    var isRecording = false
    var prefix: String?
    var sources: [Source] = []
    /// 収録中のsourceごとの取り込みの状態（daemonの`status.capture`）。停止中は空
    var captureStatuses: [CaptureStatus] = []
    /// 現在の収録の入力機材（daemonの`status.input_name`）。停止中はnil
    var inputName: String?
    var inputSpatial: Bool?
    /// 自動区切りの予定時刻。表示用。自動区切りが無効（間隔0、または未収録）ならnil。
    var nextRotationAt: Date?
    /// daemonから届いた直近の`.log`（話者分離モデルの取得進捗など）。表示用。
    var lastLog: String?
    /// 収録ごとの確定の状態。serveが伝えた収録だけが入る
    var finalizeStates: [String: FinalizeStateEvent] = [:]
    /// 「収録の話者」windowが一覧を読み直す合図
    var speakersRevision = 0
    /// `notetaked ctl panel`でライブパネルを開く要求の回数。`openWindow`はSwiftUIのviewからしか呼べないため、
    /// `openWindow`を持つviewがこの値の変化を見て開く
    var livePanelOpenRequests = 0
    /// 現在の収録（`prefix`）が開始した時刻。自動区切りの期限計算の起点。
    private var recordingStartedAt: Date?
    /// `.start`を送ってから、daemonが`recording == true`と伝えるまでの間。この間にstatusが届いても
    /// モニターを開き直さない（capture-daemonとマイクを取り合わないため）
    private var isStartPending = false
    private var startPendingTimeoutTask: Task<Void, Never>?

    init() {
        let stored = settingsStore.load()
        // didSetはinit中は発火しないため、保存し直しは`load()`が済ませ、ここでは代入だけにする。
        // scheduleRotation()も呼ばない（収録中でない起動直後は呼んでも何もしない）
        outputDirectory = stored.outputDirectory
        ownerName = stored.ownerName
        preferredInputDeviceUID = stored.preferredInputDeviceUID
        rotationIntervalHours = stored.rotationIntervalHours
        serve.delegate = self
    }

    // MARK: - Daemon lifecycle

    /// serveへ渡す引数。保存先が未設定ならnil
    private func desiredArguments() -> [String]? {
        guard let outputDirectory else { return nil }
        return [
            "serve",
            "--output", outputDirectory.path,
            "--owner", ownerName,
            "--source", "both",
            "--control", "stdio",
            "--input-device", preferredInputDeviceUID ?? InputDeviceResolution.builtInUID,
        ]
    }

    func ensureDaemon() {
        serve.ensureDaemon()
    }

    /// serveが居なくなった時に、serveが持っていた録音状態のUI側の写しをリセットする。
    /// これをしないと、録音中を理由に再起動が永久に延期されてしまう。
    private func resetRecordingUIState() {
        isRecording = false
        clearStartPending()
        updateMicMonitor()
        indicator.stopLevelReader()
        prefix = nil
        captureStatuses = []
        finalizeStates = [:]
        clearRotation()
    }

    /// 手動の起動 / 再起動。復旧用の操作のため確認は出さない
    func restartServe() {
        serve.restart()
    }

    /// serveが動いていない時のUI向け表示。動いていればnil
    var serveIndicator: IndicatorMessage? {
        IndicatorJudge.serveMessage(
            running: serve.daemonRunning, restartInSeconds: serve.restartScheduledInSeconds,
            lastExit: serve.lastServeExit)
    }

    /// アプリ終了時にdaemonを止める（再起動はしない）
    func shutdownDaemon() async {
        clearRotation()
        await serve.shutdown()
    }

    // MARK: - Errors

    /// メニューバーのアイコンを警告に替える条件。期限切れの一時表示は含めない
    var hasError: Bool {
        errors.hasActive || serveIndicator != nil
    }

    // MARK: - Indicator

    /// 現在の収録が開始した時刻（epoch ms）。収録中でなければnil
    var recordingStartedAtMS: Int64? {
        recordingStartedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
    }

    /// 1つのsourceの赤・黄・正常の判定。判定に要る収録の状態は、ここで集めて渡す
    func sourceIndicator(for source: Source, nowMS: Int64) -> IndicatorMessage {
        indicator.message(
            for: source, nowMS: nowMS,
            context: LiveIndicatorModel.RecordingContext(
                isRecording: isRecording, captureStatuses: captureStatuses,
                recordingStartedAtMS: recordingStartedAtMS, preferredInputDeviceUID: preferredInputDeviceUID,
                lastTextAtMS: { [display] in display.lastTextAtMS(for: source) }))
    }

    /// daemonの更新が止まっていれば赤。daemonが動いていない間は判定しない
    func daemonIndicator(nowMS: Int64) -> IndicatorMessage? {
        indicator.daemonMessage(daemonRunning: daemonRunning, nowMS: nowMS)
    }

    // MARK: - Commands

    func startRecording() {
        // capture-daemonがマイクを開く前に、モニターのAUHALを閉じ終えておく
        isStartPending = true
        indicator.stopMicMonitor()
        guard serve.send(.start) else {
            clearStartPending()
            return
        }
        // 収録中と伝わらないまま残らないための安全網
        startPendingTimeoutTask?.cancel()
        startPendingTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.clearStartPending()
        }
    }

    func stopRecording() {
        serve.send(.stop)
    }

    /// `notetaked ctl`が送るローカルの通知を受け付け始める。起動のたびにtokenを作ってファイルへ書き、
    /// それを添えた命令だけを受ける。tokenを書けなければ受け付けない（誰でも送れる状態にしない）
    func startListeningForControl() {
        let token: String
        do {
            token = try AppControlToken.generate()
            try AppControlToken.write(token, to: CaptureStatePaths.controlTokenURL)
        } catch {
            ServeLog.write("control: tokenを用意できないため`ctl`を受け付けない: \(error)")
            return
        }
        // 戻り値のtokenを捨てるのは、appの寿命の間ずっと登録しておくため（外す場面が無い）。leakではない
        _ = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AppControlCommand.notificationName), object: nil, queue: .main
        ) { [weak self] notification in
            // Notificationは非Sendableなので、命令の文字列だけを取り出して渡す
            let raw = notification.object as? String
            MainActor.assumeIsolated {
                self?.handleControl(message: raw, token: token)
            }
        }
    }

    /// appの終了時にtokenのファイルを消す
    func stopListeningForControl() {
        AppControlToken.remove(at: CaptureStatePaths.controlTokenURL)
    }

    /// メニューの項目と同じ処理を、同じ有効無効の条件で行う。appは前面に出さない（`panel`だけは窓を開く）。
    /// 捨てた入力はlogへ1行出すが、tokenは出さない
    private func handleControl(message: String?, token: String) {
        guard let command = AppControlCommand(message: message, token: token) else {
            ServeLog.write("control: 認められない入力を捨てた \(AppControlCommand.rejectionLabel(message: message))")
            return
        }
        guard command.isAccepted(by: recordingControls) else {
            ServeLog.write("control: \(command.rawValue)は今の状態では受け付けない")
            return
        }
        switch command {
        case .start: startRecording()
        case .stop: stopRecording()
        case .rotate: rotateRecording()
        case .panel: livePanelOpenRequests += 1
        }
    }

    private func clearStartPending() {
        startPendingTimeoutTask?.cancel()
        startPendingTimeoutTask = nil
        guard isStartPending else { return }
        isStartPending = false
        updateMicMonitor()
    }

    private func updateMicMonitor() {
        indicator.updateMicMonitor(
            windowVisible: livePanelVisible, isRecording: isRecording, isStartPending: isStartPending,
            preferredUID: preferredInputDeviceUID)
    }

    /// メニューとライブパネルの操作ボタンの有効無効
    var recordingControls: RecordingControls {
        RecordingControls(
            isRecording: isRecording, hasOutputDirectory: outputDirectory != nil, isPolishing: polish.isPolishing,
            lastFinishedPrefix: polish.lastFinishedPrefix, finalizeStates: finalizeStates)
    }

    func rotateRecording() {
        serve.send(.rotate)
    }

    func renameSpeaker(prefix: String, id: String, name: String) {
        serve.send(.renameSpeaker(prefix: prefix, id: id, name: name))
    }

    func mergeSpeakers(prefix: String, from: String, into: String) {
        serve.send(.mergeSpeakers(prefix: prefix, from: from, into: into))
    }

    func refinalize(prefix: String, speakers: Int?) {
        serve.send(.refinalize(prefix: prefix, speakers: speakers))
    }

    func copyAllToPasteboard() {
        let markdown = TranscriptRenderer.markdown(display.utterances, timeZone: .current)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }

    func openOutputFolder() {
        guard let outputDirectory else { return }
        NSWorkspace.shared.open(outputDirectory)
    }

    /// 直前に完了した収録の`timed.jsonl`を整形にかけ、`<prefix>.polished.md`を生成する
    func polishLastRecording() {
        guard recordingControls.canPolish, let outputDirectory else { return }
        polish.start(outputDirectory: outputDirectory, errors: errors) { [weak self] in self?.lastLog = $0 }
    }

    // MARK: - Auto rotation

    /// 収録開始時刻（`recordingStartedAt`）と設定間隔（`rotationIntervalHours`）から次の区切り期限を決め、
    /// 期限に`rotateRecording()`を呼ぶ予約を張り直す（待ちは`RotationScheduler`）。
    /// 設定変更（`rotationIntervalHours`のdidSet）や収録状態の変化のたびに呼ばれる
    private func scheduleRotation() {
        nextRotationAt = rotation.schedule(
            isRecording: isRecording, recordingStartedAt: recordingStartedAt, intervalHours: rotationIntervalHours
        ) { [weak self] in
            guard let self, self.isRecording else { return }
            self.rotateRecording()
        }
    }

    private func clearRotation() {
        rotation.cancel()
        recordingStartedAt = nil
        nextRotationAt = nil
    }

    // MARK: - Event handling

    private func handle(_ event: Event) {
        errors.apply(event: event)
        switch event {
        case .status(let status):
            let transition = display.apply(status: status, previousPrefix: prefix)
            if let finished = transition.finishedPrefix {
                polish.lastFinishedPrefix = finished
            }
            isRecording = status.recording
            if status.recording {
                clearStartPending()
            }
            updateMicMonitor()
            indicator.updateLevelReader(status: status, isNewRecording: transition.isNewRecording)
            prefix = status.prefix
            sources = status.sources
            inputName = status.inputName
            inputSpatial = status.inputSpatial
            captureStatuses = status.capture ?? []
            if transition.isNewRecording {
                recordingStartedAt = Date()
                scheduleRotation()
            }
            if !status.recording {
                clearRotation()
            }
            if !isRecording {
                serve.applyPendingRestart()
            }
        case .utterance(let utterance):
            display.apply(utterance)
        case .volatile(let source, let text):
            display.setVolatile(text, source: source)
        case .error(let message, _):
            ServeLog.write("error: \(message)")
        case .resolved:
            break
        case .log(let message):
            lastLog = message
            ServeLog.write("log: \(message)")
        case .inputReset:
            preferredInputDeviceUID = nil
        case .finalizeState(let state):
            finalizeStates[state.prefix] = state
        case .finalized:
            speakersRevision += 1
        }
    }
}

extension AppModel: ServeSupervisorDelegate {
    var serveArguments: [String]? { desiredArguments() }

    func serveDidStart() {
        errors.serveStarted()
    }

    func serveDidStop() {
        resetRecordingUIState()
    }

    func serveReportsError(_ message: String) {
        errors.set(key: AppErrorKey.daemon, message: message)
    }

    func serveEmitted(_ event: Event) {
        handle(event)
    }

    func serveWantsLoginItemCheck() {
        errors.checkLoginItem(register: false)
    }
}
