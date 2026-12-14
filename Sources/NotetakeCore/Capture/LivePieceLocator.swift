import Foundation

/// ライブの文字起こしの時刻（文字起こしへ最初に渡したsampleを0とするms）を、
/// 生音声のsample範囲と壁時計へ直す
public struct LivePieceLocator: Sendable {
    public struct Location: Equatable, Sendable {
        public var samples: Range<Int64>
        public var startMS: Int64
        public var endMS: Int64
        public var input: InputDevice?
    }

    /// 文字起こしへ最初に渡したsampleの番号
    public let firstSample: Int64
    public var timeline = CaptureTimeline()

    public init(firstSample: Int64) {
        self.firstSample = firstSample
    }

    /// anchorがまだ無ければnil
    public func locate(startMS: Int64, endMS: Int64) -> Location? {
        let start = firstSample + CapturePCM.samples(forMS: max(0, startMS))
        let end = max(start, firstSample + CapturePCM.samples(forMS: max(0, endMS)))
        guard let wallStart = timeline.ms(atSample: start), let wallEnd = timeline.ms(atSample: end) else {
            return nil
        }
        return Location(
            samples: start..<end, startMS: wallStart, endMS: max(wallStart, wallEnd),
            input: timeline.device(atSample: start))
    }
}
