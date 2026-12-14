import Foundation

/// 空間収録対応機材でのみ付く方位。機材の上端方向を0°、上から見て時計回り
public struct Direction: Codable, Sendable, Equatable {
    public var azimuthDeg: Double   // key: azimuth_deg、0 <= x < 360
    public var confidence: Double   // 0...1

    enum CodingKeys: String, CodingKey {
        case azimuthDeg = "azimuth_deg"
        case confidence
    }

    public init(azimuthDeg: Double, confidence: Double) {
        self.azimuthDeg = azimuthDeg
        self.confidence = confidence
    }
}
