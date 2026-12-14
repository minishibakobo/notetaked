import Foundation
import NotetakeCore

/// ライブパネルの赤・黄・正常の判定に使う実データ（音量の履歴・蓋・daemonの更新時刻）と、それを読む仕組み
/// （生音声の末尾からの音量の読み取り・停止中のマイクのモニター・1秒ごとの環境の読み直し）を持つ。
/// 収録の状態（`isRecording`など）はAppModelが持つので、判定のたびに引数で受ける
@MainActor
@Observable
final class LiveIndicatorModel {
    /// 判定に要る、AppModelが持つ収録の状態
    struct RecordingContext {
        var isRecording: Bool
        var captureStatuses: [CaptureStatus]
        var recordingStartedAtMS: Int64?
        var preferredInputDeviceUID: String?
        /// 判定するsourceの、このMacが取り込んだ最新の発話の終了時刻。全発話を走査するので、判定が要る時だけ呼ぶ
        var lastTextAtMS: () -> Int64?
    }

    /// 停止中のマイク音量。ライブwindowが開いている間だけ動く
    let micLevelMonitor = MicLevelMonitor()

    /// 蓋が閉じているか。ライブwindowが開いている間、1秒ごとに更新する
    private(set) var clamshellClosed = false
    /// `capture-actual.json`の`updated`（epoch ms）。ライブwindowが開いている間、1秒ごとに更新する
    private(set) var captureActualUpdatedMS: Int64?

    /// 収録中の音量を生音声ファイルの末尾から読む。収録中だけ持つ
    private var levelReader: RecordingLevelReader?
    /// 蓋とdaemonの更新時刻を1秒ごとに読み直すTask。ライブwindowが開いている間だけ動く
    private var environmentRefreshTask: Task<Void, Never>?

    /// 収録中は生音声から、停止中はモニターから取ったマイクの音量
    func micHistory(isRecording: Bool) -> LevelHistory {
        isRecording ? (levelReader?.histories[.mic] ?? LevelHistory()) : micLevelMonitor.history
    }

    /// system音声の音量。収録中だけ。停止中は空
    func systemHistory(isRecording: Bool) -> LevelHistory {
        isRecording ? (levelReader?.histories[.system] ?? LevelHistory()) : LevelHistory()
    }

    /// 1つのsourceの赤・黄・正常の判定。`.system`は停止中は判定しない
    func message(for source: Source, nowMS: Int64, context: RecordingContext) -> IndicatorMessage {
        if source == .system, !context.isRecording {
            return IndicatorMessage(severity: .normal, text: "")
        }
        let status = context.captureStatuses.first { $0.source == source }
        if source == .mic {
            let micUnavailable = context.isRecording
                ? status?.state == .retrying
                : micLevelMonitor.unavailableReason != nil
            if let lid = IndicatorJudge.lidClosedMessage(
                clamshellClosed: clamshellClosed, micUnavailable: micUnavailable)
            {
                return lid
            }
        }
        let lidClosedBuiltInMic = source == .mic && clamshellClosed
            && (context.preferredInputDeviceUID ?? InputDeviceResolution.builtInUID) == InputDeviceResolution.builtInUID
        return IndicatorJudge.judge(SourceIndicatorInput(
            history: source == .mic
                ? micHistory(isRecording: context.isRecording) : systemHistory(isRecording: context.isRecording),
            captureState: status?.state,
            captureReason: status?.reason,
            recording: context.isRecording,
            recordingStartedAtMS: context.recordingStartedAtMS,
            lastTextAtMS: context.lastTextAtMS(),
            nowMS: nowMS,
            lidClosedBuiltInMic: lidClosedBuiltInMic,
            zeroSilenceIsAnomaly: source == .mic))
    }

    /// daemonの更新が止まっていれば赤。daemonが動いていない間は判定しない
    func daemonMessage(daemonRunning: Bool, nowMS: Int64) -> IndicatorMessage? {
        guard daemonRunning else { return nil }
        return IndicatorJudge.judgeDaemon(lastUpdatedMS: captureActualUpdatedMS, nowMS: nowMS)
    }

    /// ウィンドウの表示・収録中・開始待ちから、モニターを動かすか止めるかを決める
    func updateMicMonitor(
        windowVisible: Bool, isRecording: Bool, isStartPending: Bool, preferredUID: String?
    ) {
        if MicMonitorPolicy.shouldMonitor(
            windowVisible: windowVisible, isRecording: isRecording, isStartPending: isStartPending)
        {
            micLevelMonitor.start(preferredUID: preferredUID)
        } else {
            micLevelMonitor.stop()
        }
    }

    /// 収録の開始でマイクを開く前に、モニターを止める
    func stopMicMonitor() {
        micLevelMonitor.stop()
    }

    /// ライブwindowが開いている間だけ、蓋とdaemonの更新時刻を1秒ごとに読み直す
    func setEnvironmentRefresh(active: Bool) {
        if active {
            guard environmentRefreshTask == nil else { return }
            environmentRefreshTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    self.clamshellClosed = ClamshellState.isClosed()
                    self.captureActualUpdatedMS =
                        (try? JSONFile.read(CaptureActualState.self, from: CaptureStatePaths.captureActualURL))?.updated
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            }
        } else {
            environmentRefreshTask?.cancel()
            environmentRefreshTask = nil
        }
    }

    /// 収録の開始・区切りで音量の読み取りを張り直し、停止で片付ける
    func updateLevelReader(status: StatusEvent, isNewRecording: Bool) {
        if !status.recording {
            stopLevelReader()
        } else if isNewRecording, let prefix = status.prefix {
            levelReader?.stop()
            let reader = RecordingLevelReader(
                prefix: prefix, sources: status.sources.filter { $0 == .mic || $0 == .system })
            reader.start()
            levelReader = reader
        }
    }

    func stopLevelReader() {
        levelReader?.stop()
        levelReader = nil
    }
}
