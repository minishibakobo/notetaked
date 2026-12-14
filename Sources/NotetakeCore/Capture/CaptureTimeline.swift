import Foundation

/// `.meta.jsonl`のanchorとdevice行から、sample番号を壁時計と入力機器へ対応させる
public struct CaptureTimeline: Equatable, Sendable {
    public struct DeviceChange: Equatable, Sendable {
        public var sample: Int64
        public var device: InputDevice
    }

    /// `sample`から`endSample`の手前までの方位
    public struct DirectionSpan: Equatable, Sendable {
        public var sample: Int64
        public var endSample: Int64
        public var direction: Direction
    }

    /// sample番号の昇順
    public private(set) var anchors: [CaptureAnchor] = []
    /// sample番号の昇順
    public private(set) var devices: [DeviceChange] = []
    /// sample番号の昇順。空間収録でなければ空
    public private(set) var directions: [DirectionSpan] = []

    public init(lines: [CaptureMetaLine] = []) {
        for line in lines {
            apply(line)
        }
    }

    public mutating func apply(_ line: CaptureMetaLine) {
        switch line {
        case .anchor(let anchor):
            let index = anchors.firstIndex { $0.sample > anchor.sample } ?? anchors.count
            anchors.insert(anchor, at: index)
        case .device(let sample, let device):
            let index = devices.firstIndex { $0.sample > sample } ?? devices.count
            devices.insert(DeviceChange(sample: sample, device: device), at: index)
        case .direction(let sample, let endSample, let direction):
            let index = directions.firstIndex { $0.sample > sample } ?? directions.count
            directions.insert(DirectionSpan(sample: sample, endSample: endSample, direction: direction), at: index)
        case .state:
            break
        }
    }

    /// sampleの壁時計。そのsample以前で最後のanchorから16kHzで進めて求める。
    /// 最初のanchorより前のsampleは、最初のanchorから戻して求める。anchorが無ければnil
    public func ms(atSample sample: Int64) -> Int64? {
        guard let anchor = Self.last(in: anchors, atOrBefore: sample, key: \.sample) ?? anchors.first else {
            return nil
        }
        return anchor.ms + CapturePCM.ms(forSamples: sample - anchor.sample)
    }

    /// sampleを拾った入力機器。device行が無ければnil
    public func device(atSample sample: Int64) -> InputDevice? {
        (Self.last(in: devices, atOrBefore: sample, key: \.sample) ?? devices.first)?.device
    }

    /// sample範囲に重なる方位の行のうち、重なるsample数が最も多い行の方位。同数なら先の行。
    /// 時間の合わせ方は`ms(atSample:)`と同じsample番号で行う（anchorの揺れに影響されない）。
    /// 重なる行が無ければnil。長さ0の範囲は、そのsampleを含む行を重なりとして数える
    public func dominantDirection(inSamples range: Range<Int64>) -> Direction? {
        let upper = max(range.upperBound, range.lowerBound + 1)
        var best: (overlap: Int64, direction: Direction)?
        for span in directions {
            let overlap = min(upper, span.endSample) - max(range.lowerBound, span.sample)
            guard overlap > 0, overlap > (best?.overlap ?? 0) else { continue }
            best = (overlap, span.direction)
        }
        return best?.direction
    }

    private static func last<Element>(
        in elements: [Element], atOrBefore sample: Int64, key: (Element) -> Int64
    ) -> Element? {
        var low = 0
        var high = elements.count
        while low < high {
            let middle = (low + high) / 2
            if key(elements[middle]) <= sample {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low == 0 ? nil : elements[low - 1]
    }
}
