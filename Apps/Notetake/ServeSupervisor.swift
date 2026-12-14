import AppKit
import Foundation
import NotetakeCore

extension Bundle {
    /// このappのbundleに同梱した`notetaked`
    var notetakedExecutableURL: URL? {
        executableURL?.deletingLastPathComponent().appendingPathComponent("notetaked")
    }
}

/// `ServeSupervisor`が、設定・録音の状態・エラーの記録を持つ側（`AppModel`）へ問い合わせ、知らせる口
@MainActor
protocol ServeSupervisorDelegate: AnyObject {
    /// serveへ渡す引数。保存先が未設定ならnil（serveは起動しない）
    var serveArguments: [String]? { get }
    var isRecording: Bool { get }
    /// serveの起動に成功した
    func serveDidStart()
    /// serveが居なくなった。serveが持っていた録音状態のUI側の写しを捨てる
    func serveDidStop()
    func serveReportsError(_ message: String)
    /// 今のserveが出したevent。置き換え済み・強制終了済みのserveのeventは渡さない
    func serveEmitted(_ event: Event)
    func serveWantsLoginItemCheck()
}

/// `notetaked serve`（と、そのcapture-daemon）の起動・再起動・見張り。
/// 起動の要否の判定表は`ServeLaunchDecision`、再起動の間隔は`ServeRestartPolicy`、終了時の判断は`ServeExitPolicy`
/// （いずれもCore）に任せ、ここは判定の結果を実行して、Processと予約の`Task`を持つ。
/// 見張りは`ServeHealthWatch`、孤児の掃除は`OrphanServeReaper`
@MainActor
@Observable
final class ServeSupervisor {
    @ObservationIgnored weak var delegate: (any ServeSupervisorDelegate)?

    private(set) var daemonRunning = false
    /// 再起動の予約が実行されるまでの残り秒数（予約が無ければnil）
    private(set) var restartScheduledInSeconds: Int?
    /// 直近のserveの終了理由（"code 1" / "signal 9"）
    private(set) var lastServeExit: String?

    private var client: DaemonClient?
    /// `client`が起動した時刻。heartbeat監視の起動直後猶予期間の起点（起動〜資産読込〜resumeの
    /// 正常な待ち時間をハング誤検知しないため）。
    private var daemonStartedAt: Date?
    private let captureSupervisor: CaptureDaemonSupervisor?
    private var healthWatch: ServeHealthWatch?
    private var launchedArguments: [String]?
    /// serveが続けて短命に終わった回数。`ServeRestartPolicy`が再起動の待ち時間の伸ばし方を決める
    private var consecutiveServeFailures = 0
    /// 予約中の再起動。あるあいだは重複して予約しない
    private var restartScheduledTask: Task<Void, Never>?
    /// 録音中である、または再起動処理が進行中であるために延期している再起動要求がある状態。
    private var restartPending = false
    /// 旧daemonの`terminate()`待ち〜新daemon起動までの間、再起動処理が同時に2つ走らないようにする排他フラグ。
    private var restartInFlight = false
    /// アプリ終了処理中は新規daemonを起動しない。
    private var isShuttingDown = false
    /// 進行中の`performRestart()`のTask。`shutdown()`が旧daemonの終了完了を待つために保持する。
    private var restartTask: Task<Void, Never>?

    init() {
        if let executableURL = Bundle.main.notetakedExecutableURL {
            captureSupervisor = CaptureDaemonSupervisor(executableURL: executableURL)
        } else {
            captureSupervisor = nil
        }
        healthWatch = ServeHealthWatch(
            captureSupervisor: captureSupervisor,
            hooks: ServeHealthWatch.Hooks(
                snapshot: { [weak self] in self?.healthSnapshot() ?? .idle },
                onTick: { [weak self] in self?.delegate?.serveWantsLoginItemCheck() },
                onSafetyNetRestart: { [weak self] in self?.scheduleRestart() },
                onHung: { [weak self] in await self?.recoverFromHang() }))
    }

    /// 起動中のserveへコマンドを送る。serveが居なければ送らずfalse
    @discardableResult
    func send(_ command: Command) -> Bool {
        guard let client else { return false }
        client.send(command)
        return true
    }

    // MARK: - 見張り

    private func healthSnapshot() -> ServeHealthWatch.Snapshot {
        ServeHealthWatch.Snapshot(
            isShuttingDown: isShuttingDown, daemonRunning: daemonRunning, restartInFlight: restartInFlight,
            restartScheduled: restartScheduledTask != nil, hasServeArguments: delegate?.serveArguments != nil,
            startedAt: daemonStartedAt)
    }

    private func recoverFromHang() async {
        delegate?.serveReportsError("serveが応答しないため、止めて起動し直します")
        await client?.forceKill()
        // forceKill()で止めた後も、handleExit()のprocess.terminationHandler経由の
        // 到達を待たずここで確実にリセットする（ensureDaemon()の早期returnガードが
        // daemonRunning==trueのままだと再起動をブロックし続けるため）。
        client = nil
        daemonRunning = false
        recordServeFailure()
        scheduleRestart()
    }

    // MARK: - 起動・再起動

    /// 保存先が設定されていればdaemonを起動する。既に起動中で設定（引数）が変わっていなければ何もしない。
    /// 引数が変わっていれば旧daemonを終了して新daemonを起動するが、録音中・再起動処理が進行中の場合は延期し、
    /// `restartPending`を立てて後で再度`ensureDaemon()`が呼ばれた時に適用する（判定は`ServeLaunchDecision`）。
    /// 再起動が実際に走る時点の設定を反映するため、引数は要求時ではなく起動直前（`launchLatest()`内）で
    /// 都度計算し直す。
    func ensureDaemon() {
        let arguments = delegate?.serveArguments
        let decision = ServeLaunchDecision.decide(
            isShuttingDown: isShuttingDown, hasOutputDirectory: arguments != nil, restartInFlight: restartInFlight,
            isRunningWithCurrentArguments: daemonRunning && launchedArguments == arguments,
            isRecording: delegate?.isRecording ?? false)
        if decision != .shuttingDown { captureSupervisor?.start() }
        switch decision {
        case .shuttingDown, .noOutputDirectory:
            break
        case .deferRestart:
            restartPending = true
        case .keepRunning:
            restartPending = false
        case .restartNow:
            restartPending = false
            performRestart()
        }
    }

    /// 録音が止まった時。延期していた再起動があれば適用する
    func applyPendingRestart() {
        guard restartPending else { return }
        ensureDaemon()
    }

    /// 旧daemon（あれば）を終了してから、その時点の最新設定で新daemonを起動する。
    /// `restartInFlight`により、この処理が完了するまで新たな再起動は`ensureDaemon()`側で延期される。
    private func performRestart() {
        restartInFlight = true
        let oldClient = client
        client = nil
        let wasRecording = delegate?.isRecording ?? false
        restartTask = Task { @MainActor [weak self] in
            if let oldClient {
                await oldClient.terminate(wasRecording: wasRecording)
            }
            guard let self else { return }
            self.restartInFlight = false
            self.restartTask = nil
            guard !self.isShuttingDown else { return }
            self.launchLatest()
            if self.restartPending {
                self.restartPending = false
                self.ensureDaemon()
            }
        }
    }

    private func launchLatest() {
        guard let arguments = delegate?.serveArguments else { return }
        launchedArguments = arguments
        startClient(arguments: arguments)
    }

    private func startClient(arguments: [String]) {
        guard let executable = Bundle.main.notetakedExecutableURL else {
            delegate?.serveReportsError("notetakedの実行ファイルが見つかりません")
            return
        }
        let newClient = DaemonClient(
            executable: executable,
            arguments: arguments,
            onEvent: { [weak self] eventClient, event in self?.handle(event, from: eventClient) },
            onExit: { [weak self] exitedClient, code, reason in self?.handleExit(exitedClient, code, reason) }
        )
        do {
            try newClient.start()
            client = newClient
            daemonRunning = true
            daemonStartedAt = Date()
            delegate?.serveDidStart()
        } catch {
            delegate?.serveReportsError("daemonの起動に失敗しました: \(error.localizedDescription)")
            daemonRunning = false
            // 起動できなかった場合も待ち時間を伸ばす
            consecutiveServeFailures = ServeExitPolicy.consecutiveFailuresAfterLaunchError(previous: consecutiveServeFailures)
        }
    }

    /// 置き換え済み・強制終了済みのserveが最後に出したeventは捨てる。受け取ると、そのserveの失敗で立てた
    /// `daemon`のエラーを、生きている証拠として誤って消してしまう（`handleExit`と同じ識別）
    private func handle(_ event: Event, from eventClient: DaemonClient) {
        guard eventClient === client else { return }
        delegate?.serveEmitted(event)
    }

    /// 終了したclientが現在`self.client`が保持しているものと一致する場合のみ処理する。
    /// 置き換え済み（`performRestart()`で`client = nil`にした後の旧client）や意図的に終了させた
    /// （`shutdown()`で`client = nil`にした後の）clientのexitは、その時点で既に`self.client`と
    /// 一致しなくなっているため自動的に無視され、誤った再起動カウントやクラッシュ扱いを防げる。
    private func handleExit(_ exitedClient: DaemonClient, _ code: Int32, _ reason: Process.TerminationReason) {
        guard exitedClient === client else { return }
        client = nil
        daemonRunning = false
        let verdict = ServeExitPolicy.verdict(code: code, terminatedBySignal: reason == .uncaughtSignal)
        lastServeExit = verdict.exitText
        recordServeFailure()
        delegate?.serveDidStop()
        if verdict.reportsError {
            delegate?.serveReportsError("daemonが予期せず終了しました (\(verdict.exitText))")
        }
        scheduleRestart()
    }

    /// 手動の起動 / 再起動。応答しないserveや孤児を`SIGKILL`し、予約中の再起動を取り消して即起動する。
    /// quitは送らない（望む状態が残り、起動し直したserveが同じ収録を引き継ぐ）。復旧用の操作のため確認は出さない
    func restart() {
        guard !isShuttingDown else { return }
        restartScheduledTask?.cancel()
        restartScheduledTask = nil
        restartScheduledInSeconds = nil
        consecutiveServeFailures = 0
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.restartTask?.value
            guard !self.isShuttingDown else { return }
            if let oldClient = self.client {
                self.client = nil
                self.daemonRunning = false
                await oldClient.forceKill()
            }
            OrphanServeReaper.reap(ownClientPid: self.client?.processIdentifier)
            self.delegate?.serveDidStop()
            self.ensureDaemon()
        }
    }

    /// serveの生存秒から連続失敗回数を更新する。長く動いていたなら起動できていたとみなして数え直す
    private func recordServeFailure() {
        consecutiveServeFailures = ServeExitPolicy.consecutiveFailures(
            previous: consecutiveServeFailures, startedAt: daemonStartedAt, now: Date())
    }

    /// 回数で諦めず、連続失敗が続くほど待ち時間を伸ばして再起動を予約し続ける。
    /// serveが戻らないままだと収録が止まったままになるため。予約中は重複して予約しない
    private func scheduleRestart() {
        guard restartScheduledTask == nil else { return }
        let delay = ServeRestartPolicy.delaySeconds(afterFailures: consecutiveServeFailures)
        restartScheduledInSeconds = delay
        restartScheduledTask = Task { @MainActor [weak self] in
            var remaining = delay
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                remaining -= 1
                self.restartScheduledInSeconds = remaining
            }
            guard let self, !Task.isCancelled else { return }
            self.restartScheduledTask = nil
            self.restartScheduledInSeconds = nil
            self.ensureDaemon()
        }
    }

    /// アプリ終了時にdaemonを止める（再起動はしない）。MainActorをブロックせず、quit送信〜終了待ちを待機できる。
    /// `isShuttingDown`を立てることで、進行中の`performRestart()`が完了しても新daemonを起動しないようにする。
    /// 再起動が進行中（`client == nil`だが旧daemonの`terminate()`をまだ待っている状態）の場合に備えて、
    /// まず`restartTask`の完了を待ってから、その時点で残っている`client`（あれば）を終了させる。
    /// こうしないと、旧daemonがまだforce-terminateされる前にアプリが終了し、孤児daemonが残る。
    func shutdown() async {
        isShuttingDown = true
        healthWatch?.stop()
        restartScheduledTask?.cancel()
        restartScheduledTask = nil
        restartScheduledInSeconds = nil
        await captureSupervisor?.stop()
        await restartTask?.value
        restartInFlight = false
        restartPending = false
        guard let client else { return }
        self.client = nil
        await client.terminate(wasRecording: delegate?.isRecording ?? false)
        daemonRunning = false
    }
}
