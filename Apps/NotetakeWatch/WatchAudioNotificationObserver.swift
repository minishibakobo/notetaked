import AVFoundation
import Foundation

/// 中断・音声サービスの再起動・engineの構成変更の購読。起こった事実を`MainActor`の呼び出し先へ渡すだけで、
/// 記録も状態の遷移も呼び出し側（`WatchRecorder`）が決める。
/// closureは通知を投げたスレッドで呼ばれるため`@Sendable`を明示し、値だけ取り出してMainActorへ渡す
@MainActor
final class WatchAudioNotificationObserver {
    struct Handlers {
        let interruptionBegan: @MainActor (_ detail: String) -> Void
        let interruptionEnded: @MainActor (_ shouldResume: Bool) -> Void
        let mediaServicesReset: @MainActor () -> Void
        let configurationChanged: @MainActor () -> Void
    }

    private var observers: [NSObjectProtocol] = []
    private var configurationObserver: NSObjectProtocol?
    private var handlers: Handlers?

    /// initで1回だけ呼ぶ。engineの構成変更の購読は`observeConfigurationChange(of:)`で別に付ける
    func start(handlers: Handlers, engine: AVAudioEngine) {
        self.handlers = handlers
        let center = NotificationCenter.default
        let interruption: NSObjectProtocol = center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { @Sendable [weak self] (notification: Notification) in
            let typeValue: UInt? = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue: UInt = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let shouldResume: Bool = AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume)
            // 復帰時のsuspend由来のbeganを通話と区別するため、reasonとwasSuspendedを記録に残す。
            // wasSuspendedのキーはSDK上で非推奨のため、定数を使わず文字列で読む（warningを出さない）
            let reasonValue: UInt? = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
            let wasSuspended: Bool? = notification.userInfo?["AVAudioSessionInterruptionWasSuspendedKey"] as? Bool
            let beganDetail: String = "reason:\(reasonValue.map { String($0) } ?? "nil") wasSuspended:\(wasSuspended.map { String($0) } ?? "nil")"
            Task { @MainActor [weak self] in
                guard let typeValue, let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                switch type {
                case .began:
                    self?.handlers?.interruptionBegan(beganDetail)
                case .ended:
                    self?.handlers?.interruptionEnded(shouldResume)
                @unknown default:
                    break
                }
            }
        }
        let reset: NSObjectProtocol = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
        ) { @Sendable [weak self] (_: Notification) in
            Task { @MainActor [weak self] in
                self?.handlers?.mediaServicesReset()
            }
        }
        observers = [interruption, reset]
        observeConfigurationChange(of: engine)
    }

    /// engineの構成変更の購読。engineを作り直したら付け直す（`object: engine`が古いengineのままにならないように）
    func observeConfigurationChange(of engine: AVAudioEngine) {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { @Sendable [weak self] (_: Notification) in
            Task { @MainActor [weak self] in
                self?.handlers?.configurationChanged()
            }
        }
    }
}
