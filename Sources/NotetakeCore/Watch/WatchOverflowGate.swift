import Foundation

/// 待ち行列の溢れの判定。上限と下限の間で行き来しないよう、捨て始めたら下限まで捨て続ける
public struct WatchOverflowGate: Sendable, Equatable {
    /// 4096 frame・48kHzで約20秒
    public static let highWatermark = 240
    public static let lowWatermark = 24

    public enum Decision: Sendable, Equatable {
        case write
        case dropStartingOverflow(depth: Int)
        case drop
        case resume(droppedBuffers: Int, maxDepth: Int)
    }

    private var dropping = false
    private var droppedBuffers = 0
    private var maxDepth = 0

    public init() {}

    public mutating func decide(depth: Int) -> Decision {
        if !dropping {
            guard depth > Self.highWatermark else { return .write }
            dropping = true
            droppedBuffers = 1
            maxDepth = depth
            return .dropStartingOverflow(depth: depth)
        }
        if depth > Self.lowWatermark {
            droppedBuffers += 1
            maxDepth = max(maxDepth, depth)
            return .drop
        }
        let resumed = Decision.resume(droppedBuffers: droppedBuffers, maxDepth: maxDepth)
        dropping = false
        droppedBuffers = 0
        maxDepth = 0
        return resumed
    }
}
