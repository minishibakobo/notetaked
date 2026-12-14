import Foundation

/// 1つのsourceの判定に要る入力。時刻はすべてms
public struct SourceIndicatorInput: Sendable, Equatable {
    public var history: LevelHistory
    public var captureState: CaptureSourceState?
    public var captureReason: String?
    public var recording: Bool
    public var recordingStartedAtMS: Int64?
    public var lastTextAtMS: Int64?
    public var nowMS: Int64
    /// 蓋が閉じていて、収録するmicが内蔵。この時の無音・欠測は想定どおりなので赤にしない
    public var lidClosedBuiltInMic: Bool
    /// ちょうど-120 dBFSの無音を異常とみなす。何も再生していないsystem音声は常にこの値になるため、systemはfalse
    public var zeroSilenceIsAnomaly: Bool

    public init(
        history: LevelHistory,
        captureState: CaptureSourceState?,
        captureReason: String?,
        recording: Bool,
        recordingStartedAtMS: Int64?,
        lastTextAtMS: Int64?,
        nowMS: Int64,
        lidClosedBuiltInMic: Bool = false,
        zeroSilenceIsAnomaly: Bool = true
    ) {
        self.history = history
        self.captureState = captureState
        self.captureReason = captureReason
        self.recording = recording
        self.recordingStartedAtMS = recordingStartedAtMS
        self.lastTextAtMS = lastTextAtMS
        self.nowMS = nowMS
        self.lidClosedBuiltInMic = lidClosedBuiltInMic
        self.zeroSilenceIsAnomaly = zeroSilenceIsAnomaly
    }
}
