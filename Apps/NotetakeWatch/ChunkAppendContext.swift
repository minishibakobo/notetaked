import Foundation
import NotetakeCore

/// `ChunkWriter.append`へ渡す、小片の要約に足す値
struct ChunkAppendContext: Sendable {
    let batteryLevel: Double?
    let queueDepth: Int
}
