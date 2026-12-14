import Foundation
import NotetakeCore

/// Watch受信モード（無音再生で背面に生き、Watchの小片を随時受け取る）の入切と、12時間の自動offの見張り。
/// 再生・audio sessionの扱いは`WatchListener`が持ち、入切の判定は`WatchListeningMode`（Core）が持つ。
/// 入切は`UserDefaults`へ保存する
@MainActor
@Observable
final class WatchListeningController {
    private static let defaultsKey = "watchListeningMode"

    private(set) var mode: WatchListeningMode = {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
            let mode = try? JSONDecoder().decode(WatchListeningMode.self, from: data)
        else { return WatchListeningMode() }
        return mode
    }()
    /// マイクが閉じ終わるまで真（`MobileModel.isRecording`は停止の押下で偽になるが、`recorder.stop()`はその後に終わる）。
    /// 無音再生の判定にはこちらを使い、`AVCaptureSession`が生きている間にaudio sessionを触らない
    var isMicBusy = false
    private var listener: WatchListener?
    /// 無音再生で背面に生き続けるので、12時間の自動offは期限まで待つタスクで見張る
    private var expiryTask: Task<Void, Never>?

    var isPlaying: Bool { listener?.isPlaying ?? false }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            mode.enable(atMS: Date().epochMS)
        } else {
            mode.disable()
        }
        apply()
    }

    /// 入切・mic収録の開始と停止・中断の終わり・前面化のたびに呼ぶ。
    /// mic収録中も無音再生を止めない（Watchの小片を受け取り続ける）。audio sessionの扱いは`WatchListener`が持つ
    func apply() {
        let nowMS = Date().epochMS
        expiryTask?.cancel()
        expiryTask = nil
        switch mode.decide(nowMS: nowMS) {
        case .play:
            ensureListener().play(micActive: isMicBusy)
        case .stop:
            listener?.stop(micActive: isMicBusy)
        case .stopAndDisable:
            listener?.stop(micActive: isMicBusy)
            mode.disable()
        }
        if let remaining = mode.remainingUntilAutoOffMS(nowMS: nowMS) {
            expiryTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(remaining))
                if Task.isCancelled { return }
                self?.apply()
            }
        }
        if let data = try? JSONEncoder().encode(mode) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private func ensureListener() -> WatchListener {
        if let listener { return listener }
        let created = WatchListener(onInterruptionEnded: { [weak self] in self?.apply() })
        listener = created
        return created
    }
}
