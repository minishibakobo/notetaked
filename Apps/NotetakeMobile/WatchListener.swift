import AVFoundation
import Foundation

/// Watch受信モードの無音再生。`.playback` + `.mixWithOthers`で無音を繰り返し再生し、背面で生き続ける。
///
/// iPhoneのmic収録中も止めない（Watchの小片を受け取り続けるため）。mic収録は`AVCaptureSession`が
/// 共有のaudio sessionをPlayAndRecordに組む（`automaticallyConfiguresApplicationAudioSession`は既定の真。
/// `Recorder.start(mixWithOthers:)`が`configuresApplicationAudioSessionToMixWithOthers`で、`.mixWithOthers`をそろえる）。
/// そのため、mic収録の間は次を守る。
/// - categoryを設定しない（`.playback`へ戻すと入力が消え、収録が止まる）
/// - `setActive(false)`を呼ばない（共有のsessionを閉じると、マイクの入力も閉じる）
/// - 再生は続ける。PlayAndRecordも`.mixWithOthers`も再生を許す
/// mic収録が終わったら、`play(micActive: false)`が`.playback`へ戻す
@MainActor
final class WatchListener {
    private var player: AVAudioPlayer?
    private var observer: NSObjectProtocol?
    private let onInterruptionEnded: @MainActor () -> Void

    var isPlaying: Bool { player?.isPlaying ?? false }

    init(onInterruptionEnded: @escaping @MainActor () -> Void) {
        self.onInterruptionEnded = onInterruptionEnded
    }

    /// 再生していなければ始め、再生中ならaudio sessionを整え直す（mic収録の始まり・終わりで、sessionが
    /// 切り替わったり閉じられたりしても、無音再生を続けるため）。中断の後は`isPlaying`が偽になっているので、作り直して再開する
    func play(micActive: Bool) {
        do {
            let session = AVAudioSession.sharedInstance()
            if !micActive {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
            if isPlaying { return }
            let player = try AVAudioPlayer(data: Self.silentWAV())
            player.numberOfLoops = -1
            guard player.play() else {
                Diag.log("watch listener: play() returned false")
                if !micActive { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
                return
            }
            self.player = player
            observeInterruptions()
            RelayTrace.record(.listeningStarted)
        } catch {
            Diag.log("watch listener: start failed \(error)")
            if !micActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func stop(micActive: Bool) {
        guard let player else { return }
        player.stop()
        self.player = nil
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        // 他のappの音を戻させる。mic収録中は共有のsessionを閉じない（マイクの入力も閉じるため）
        if !micActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        RelayTrace.record(.listeningStopped)
    }

    private func observeInterruptions() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let raw, AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            MainActor.assumeIsolated { self?.onInterruptionEnded() }
        }
    }

    /// 1秒・8kHz・mono・16bitの無音のWAV
    private static func silentWAV() -> Data {
        let sampleRate: UInt32 = 8_000
        let dataSize = sampleRate * 2
        var data = Data()
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(36 + dataSize)
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(sampleRate)
        append32(sampleRate * 2)
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
