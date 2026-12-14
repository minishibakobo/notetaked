import Foundation

/// sample番号と壁時計（epoch ms）の対応
public struct CaptureAnchor: Codable, Equatable, Sendable {
    public var sample: Int64
    public var ms: Int64

    public init(sample: Int64, ms: Int64) {
        self.sample = sample
        self.ms = ms
    }
}
