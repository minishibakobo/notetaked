import Foundation

/// 小片1つ分のレベル。iPhoneが小片の受領記録から集計する
public struct WatchChunkLevel: Codable, Sendable, Equatable {
    public var index: Int
    public var startAtMS: Int64
    public var durationMS: Int64?
    public var maxDBFS: Double?
    public var meanDBFS: Double?

    public init(index: Int, startAtMS: Int64, durationMS: Int64? = nil, maxDBFS: Double? = nil, meanDBFS: Double? = nil) {
        self.index = index
        self.startAtMS = startAtMS
        self.durationMS = durationMS
        self.maxDBFS = maxDBFS
        self.meanDBFS = meanDBFS
    }

    private enum CodingKeys: String, CodingKey {
        case index
        case startAtMS = "start_at_ms"
        case durationMS = "duration_ms"
        case maxDBFS = "max_dbfs"
        case meanDBFS = "mean_dbfs"
    }
}
