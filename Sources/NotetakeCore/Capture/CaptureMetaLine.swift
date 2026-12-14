import Foundation

/// `<source>.meta.jsonl`の1行
public enum CaptureMetaLine: Equatable, Sendable {
    /// sample番号と壁時計の対応。その後のsampleは16kHzで進める
    case anchor(CaptureAnchor)
    /// そのsample以降の入力機器。micだけが書く
    case device(sample: Int64, device: InputDevice)
    /// 取り込みの停止と再開、書き込みの失敗の記録。表示と調査に使う
    case state(sample: Int64, ms: Int64, state: CaptureSourceState, reason: String?)
    /// `sample`から`endSample`の手前までの水平方位。空間収録（FOA）のiPhoneだけが書く。
    /// 収録後の確定が、発話の時間範囲に重なる方位から場所のラベルを作る
    case direction(sample: Int64, endSample: Int64, direction: Direction)
}

extension CaptureMetaLine: Codable {
    private enum CodingKeys: String, CodingKey {
        case t, sample, ms, device, state, reason
        case endSample = "end_sample"
        case azimuthDeg = "azimuth_deg"
        case confidence
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .t)
        let sample = try container.decode(Int64.self, forKey: .sample)
        switch type {
        case "anchor":
            self = .anchor(CaptureAnchor(sample: sample, ms: try container.decode(Int64.self, forKey: .ms)))
        case "device":
            self = .device(sample: sample, device: try container.decode(InputDevice.self, forKey: .device))
        case "state":
            self = .state(
                sample: sample, ms: try container.decode(Int64.self, forKey: .ms),
                state: try container.decode(CaptureSourceState.self, forKey: .state),
                reason: try container.decodeIfPresent(String.self, forKey: .reason))
        case "direction":
            self = .direction(
                sample: sample, endSample: try container.decode(Int64.self, forKey: .endSample),
                direction: Direction(
                    azimuthDeg: try container.decode(Double.self, forKey: .azimuthDeg),
                    confidence: try container.decode(Double.self, forKey: .confidence)))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .t, in: container, debugDescription: "unknown meta line type \(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .anchor(let anchor):
            try container.encode("anchor", forKey: .t)
            try container.encode(anchor.sample, forKey: .sample)
            try container.encode(anchor.ms, forKey: .ms)
        case .device(let sample, let device):
            try container.encode("device", forKey: .t)
            try container.encode(sample, forKey: .sample)
            try container.encode(device, forKey: .device)
        case .state(let sample, let ms, let state, let reason):
            try container.encode("state", forKey: .t)
            try container.encode(sample, forKey: .sample)
            try container.encode(ms, forKey: .ms)
            try container.encode(state, forKey: .state)
            try container.encodeIfPresent(reason, forKey: .reason)
        case .direction(let sample, let endSample, let direction):
            try container.encode("direction", forKey: .t)
            try container.encode(sample, forKey: .sample)
            try container.encode(endSample, forKey: .endSample)
            try container.encode(direction.azimuthDeg, forKey: .azimuthDeg)
            try container.encode(direction.confidence, forKey: .confidence)
        }
    }

    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    public static func decode(line: String) throws -> CaptureMetaLine {
        try JSONDecoder().decode(CaptureMetaLine.self, from: Data(line.utf8))
    }
}
