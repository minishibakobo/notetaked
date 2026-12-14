import Foundation

/// 認識結果の1片。Speechに依存しないので、Speechが使えないplatformでも話者の割り当てなどが使える。
public struct TranscriptPiece: Sendable, Equatable {
    public var text: String
    public var startMS: Int64  // origin + audio time
    public var endMS: Int64
    public var confidence: Double?  // runの transcriptionConfidence の平均。無ければnil
    public var isFinal: Bool
    /// run単位の時間範囲付きテキスト片（`text.runs`の`audioTimeRange`から作る）。
    /// 空のテキストのrunは含まない。時間範囲を持たないrunはpiece全体の範囲を使う
    public var runs: [TranscriptRun] = []

    public init(
        text: String,
        startMS: Int64,
        endMS: Int64,
        confidence: Double?,
        isFinal: Bool,
        runs: [TranscriptRun] = []
    ) {
        self.text = text
        self.startMS = startMS
        self.endMS = endMS
        self.confidence = confidence
        self.isFinal = isFinal
        self.runs = runs
    }
}
