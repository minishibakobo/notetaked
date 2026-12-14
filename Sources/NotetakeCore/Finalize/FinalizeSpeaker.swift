import Foundation

public struct FinalizeSpeaker: Codable, Equatable, Sendable {
    public var local: String
    public var seconds: Double
    public var excerpt: String
    public var firstStartMS: Int64
    public var centroid: [Float]

    enum CodingKeys: String, CodingKey {
        case local
        case seconds
        case excerpt
        case firstStartMS = "first_start_ms"
        case centroid
    }

    public init(local: String, seconds: Double, excerpt: String, firstStartMS: Int64, centroid: [Float]) {
        self.local = local
        self.seconds = seconds
        self.excerpt = excerpt
        self.firstStartMS = firstStartMS
        self.centroid = centroid
    }
}
