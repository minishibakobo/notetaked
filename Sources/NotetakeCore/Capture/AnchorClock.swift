import Foundation

/// 書き手のanchorの判定。bufferの先頭sampleの壁時計が、直前のanchorから16kHzで進めた時刻と
/// 250msを超えてずれたら新しいanchorを返す。音声が途切れた場合も、音声の時計が壁時計からずれた場合も
/// この規則で扱う。250msはcallbackの揺らぎより大きく、別の機器の発話を統合する許容幅（1秒）より小さい
public struct AnchorClock: Sendable {
    public static let toleranceMS: Int64 = 250

    private var last: CaptureAnchor?

    public init() {}

    public mutating func anchor(forBufferStartingAt sample: Int64, wallClockMS: Int64) -> CaptureAnchor? {
        if let last {
            let predicted = last.ms + CapturePCM.ms(forSamples: sample - last.sample)
            if abs(wallClockMS - predicted) <= Self.toleranceMS {
                return nil
            }
        }
        let anchor = CaptureAnchor(sample: sample, ms: wallClockMS)
        last = anchor
        return anchor
    }

    /// 書き込み先を開いた時に呼ぶ。次のbufferで必ずanchorを返す
    public mutating func reset() {
        last = nil
    }
}
