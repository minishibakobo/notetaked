import Foundation
import NotetakeCore

/// capture-daemonとの状態ファイルのやりとり。望む状態（収録中・停止）を書き、実状態を読んで変化を求め、
/// 表示のための取り込みの状態を持つ。`ServeSession`の直列の中で使うので、actorにせず値として持たれる。
/// エラーのkeyと出力の送りは`ServeSession`が持つ。ここは書き・読みの結果を、失敗の文（`writeStopped`）や
/// 送るべき知らせの印（`Polled`）で返すだけにし、`Event`は作らない（`.status`は送る直前に`statusEvent(recordingPrefix:)`で作らせる）
struct CaptureStateLink: Sendable {
    /// 停止の書き直しが成功した時に伝える文。書けなかった時の失敗は書いた時に伝えてある
    static let stopRewrittenLog = "capture desired stateを停止へ書き直しました"

    /// `poll`の結果。`stopRewritten`なら望む状態のエラーを回復として伝え、その後に
    /// `log` -> `.status`（`statusChanged`の時）-> `.inputReset` -> `notices`の順に送る。
    /// `.status`はここで作らない。logを送る`await`の間に停止が割り込むと、作っておいた収録中のstatusが
    /// 停止のstatusの後に届くので、送る直前に`statusEvent(recordingPrefix:)`で作らせる
    struct Polled: Sendable {
        var stopRewritten = false
        var log: String?
        var statusChanged = false
        var inputReset = false
        var notices: [String] = []
    }

    private let files: any CaptureStateFiles
    private let sources: [Source]
    /// micを固定したい入力機器のUID。nilなら既定の入力を使う
    private let inputDeviceUID: String?
    private let outputDirectory: URL
    private let device: DeviceIdentity
    private let owner: String
    /// 実状態の鮮度の判定に使う。テストが固定の時刻へ差し替える
    private let now: @Sendable () -> Date

    /// serveの寿命で1つ。収録ごとの記憶は`startWatching`で消す
    private var watcher: CaptureActualWatcher
    /// 望む状態を停止へ書けなかった。書けるまで1秒ごとに書き直す
    private var stopPending = false
    /// 直前に読めなかった実状態の失敗。同じ失敗はlogへ1度だけ出す
    private var lastActualReadError: String?
    private var statuses: [CaptureStatus] = []
    /// capture-daemonが実状態で伝えるmicの入力機器
    private var micInput: InputDevice?

    init(
        files: any CaptureStateFiles, sources: [Source], inputDeviceUID: String?, outputDirectory: URL,
        device: DeviceIdentity, owner: String, now: @escaping @Sendable () -> Date
    ) {
        self.files = files
        self.sources = sources
        self.inputDeviceUID = inputDeviceUID
        self.outputDirectory = outputDirectory
        self.device = device
        self.owner = owner
        self.now = now
        watcher = CaptureActualWatcher(startedAtMS: Self.ms(now()))
    }

    // MARK: - 望む状態

    func readDesired() throws -> CaptureDesiredState? {
        try files.readDesired()
    }

    /// 生音声ディレクトリへ`session.json`を書き、望む状態を収録中にする。
    /// 停止の書き直しが、ここで書く収録中を上書きしないよう、書く直前に取り下げる
    mutating func writeRecording(prefix: String, sessionDirectory: URL) throws {
        try files.writeSessionInfo(sessionInfo, sessionDirectory: sessionDirectory)
        stopPending = false
        try files.writeDesired(desiredState(.init(prefix: prefix, directory: sessionDirectory.path)))
    }

    /// 再起動の前に生音声のディレクトリが消えていても、段階2が出力先を辿れるよう`session.json`を書き直す
    func restoreSessionInfoIfMissing(sessionDirectory: URL) throws {
        guard !files.sessionInfoExists(sessionDirectory: sessionDirectory) else { return }
        try files.writeSessionInfo(sessionInfo, sessionDirectory: sessionDirectory)
    }

    /// 望む状態を停止にする。書けなければ書き直しを保留し、失敗の文を返す（成功ならnil）
    mutating func writeStopped() -> String? {
        do {
            try files.writeDesired(desiredState(nil))
            stopPending = false
            return nil
        } catch {
            stopPending = true
            return "failed to write capture desired state: \(error)"
        }
    }

    // MARK: - 実状態

    /// 新しい収録を始める。区切り（`keepingCapture`）なら、取り込みの状態と入力機器を引き継いで表示を途切れさせない
    mutating func startWatching(keepingCapture: Bool) {
        if !keepingCapture {
            clearSnapshot()
        }
        watcher.beginRecording(keepingSnapshot: keepingCapture)
    }

    mutating func clearSnapshot() {
        statuses = []
        micInput = nil
    }

    /// 実状態を読む繰り返しの1回分。`recordingPrefix`がnilなら収録中ではないので、保留した停止の書き直しだけ試す
    mutating func poll(recordingPrefix: String?) -> Polled {
        guard let prefix = recordingPrefix else {
            return retryStopped()
        }
        var polled = Polled()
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
                polled.log = message
            }
        }
        let changes = watcher.observe(actual, prefix: prefix, sources: sources, nowMS: Self.ms(now()))
        if let snapshot = changes.snapshot {
            statuses = snapshot.statuses
            micInput = snapshot.micInput
            polled.statusChanged = true
        }
        polled.inputReset = changes.inputReset
        polled.notices = changes.notices
        return polled
    }

    func statusEvent(recordingPrefix: String?) -> StatusEvent {
        guard let prefix = recordingPrefix else {
            return StatusEvent(recording: false, sources: [], outputDirectory: outputDirectory.path)
        }
        return StatusEvent(
            recording: true, prefix: prefix, sources: sources, inputName: micInput?.name,
            inputSpatial: micInput?.spatial, outputDirectory: outputDirectory.path,
            capture: statuses.isEmpty ? nil : statuses)
    }

    // MARK: -

    private mutating func retryStopped() -> Polled {
        guard stopPending else { return Polled() }
        do {
            try files.writeDesired(desiredState(nil))
            stopPending = false
            return Polled(stopRewritten: true, log: Self.stopRewrittenLog)
        } catch {
            // 失敗は書いた時に伝えてある。書けるまで1秒ごとに続ける
            return Polled()
        }
    }

    private var sessionInfo: CaptureSessionInfo {
        CaptureSessionInfo(outputDirectory: outputDirectory.path, device: device.id, deviceName: device.name, owner: owner)
    }

    private func desiredState(_ recording: CaptureDesiredState.Recording?) -> CaptureDesiredState {
        CaptureDesiredState(recording: recording, sources: sources, pinnedInputUID: inputDeviceUID)
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}
