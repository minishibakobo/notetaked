import Foundation

/// 一括文字起こしの結果1件。`runs`は時間範囲を持つテキスト片（音声の先頭からのms）
public struct TranscribedPhrase: Equatable, Sendable {
    public var runs: [TranscriptRun]
    public var confidence: Double?

    public init(runs: [TranscriptRun], confidence: Double?) {
        self.runs = runs
        self.confidence = confidence
    }
}
