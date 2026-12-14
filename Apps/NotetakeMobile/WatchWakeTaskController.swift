import Foundation
import NotetakeCore
import UIKit

/// Watchの合図で背面に起こされた時のbackground task（1本だけ）。いつ取り、いつ終えるかの判定は
/// Coreの`WatchWakeResponder`が持ち、ここはUIKitのtaskと、1秒ごとの見張りを持つ
@MainActor
final class WatchWakeTaskController {
    private var responder = WatchWakeResponder()
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var monitorTask: Task<Void, Never>?
    /// 受け取り箱の列に残っている小片の数。起きている間に処理し切れたかの判定に使う
    private let intakeBacklog: @MainActor () -> Int

    init(intakeBacklog: @escaping @MainActor () -> Int) {
        self.intakeBacklog = intakeBacklog
    }

    /// 合図・小片の受信・小片の処理があった。taskを終える判定の「最後の動き」を延ばす
    func activity() {
        responder.activity(atMS: Date().epochMS)
    }

    /// Watchの合図（`didReceiveMessage`）で呼ばれる。背面ならbackground taskを取り、起きている約30秒のうちに
    /// 受信→生音声への書き込みとライブの層への流し込みを済ませられるようにする。返す受領時刻は合図への返事に載る
    /// （background taskを取った後に返すので、返事の前にsuspendされない）
    func woke(_ wake: WatchWakeMessage) -> Int64 {
        let nowMS = Date().epochMS
        let application = UIApplication.shared
        let state = application.applicationState
        RelayTrace.record(
            .wakeMessage, appState: Self.appStateName(state), remainingSeconds: Self.remainingSeconds(application),
            device: wake.device, session: wake.session, index: wake.index)
        switch responder.woke(appIsActive: state == .active, atMS: nowMS) {
        case .beginTask:
            beginTask(application)
        case .keepTask, .foreground:
            break
        }
        return nowMS
    }

    private func beginTask(_ application: UIApplication) {
        backgroundTaskID = application.beginBackgroundTask(withName: "watch-relay") { [weak self] in
            // 期限。重い処理はせず、taskを終えて記録するだけ
            MainActor.assumeIsolated { self?.taskExpired() }
        }
        RelayTrace.record(
            .taskBegan, appState: Self.appStateName(application.applicationState),
            remainingSeconds: Self.remainingSeconds(application))
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if self.endTaskIfDone() { return }
            }
        }
    }

    /// 1秒ごと。仕事が済んだか期限が近ければtaskを終える。終えたらtrue
    private func endTaskIfDone() -> Bool {
        guard responder.holdsTask else { return true }
        guard responder.shouldEnd(progress()) else { return false }
        // ライブの認識の末尾がsuspendで失われても、生音声は書き込み済みなので、確定（L3）が補う。ここでは閉じない
        finish(event: .taskEnded)
        return true
    }

    private func progress() -> WatchWakeResponder.Progress {
        WatchWakeResponder.Progress(
            intakeBacklog: intakeBacklog(),
            remainingSeconds: UIApplication.shared.backgroundTimeRemaining,
            nowMS: Date().epochMS)
    }

    private func taskExpired() {
        guard responder.holdsTask else { return }
        finish(event: .taskExpired)
    }

    /// taskを終える（取り残すとiOSにappを殺される）。止まった小片は受け取り箱に残り、
    /// 次の合図か前面化の`recover`で続きから処理される
    private func finish(event: RelayTraceEvent) {
        monitorTask?.cancel()
        monitorTask = nil
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        responder.taskEnded()
        let application = UIApplication.shared
        RelayTrace.record(
            event, appState: Self.appStateName(application.applicationState),
            remainingSeconds: Self.remainingSeconds(application))
        if identifier != .invalid { application.endBackgroundTask(identifier) }
    }

    private static func appStateName(_ state: UIApplication.State) -> String {
        switch state {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    /// 前面の時は残り時間が無限大に近いので記録しない
    private static func remainingSeconds(_ application: UIApplication) -> Double? {
        let remaining = application.backgroundTimeRemaining
        return remaining < 100_000 ? remaining : nil
    }
}
