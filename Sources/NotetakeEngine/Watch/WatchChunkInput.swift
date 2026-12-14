import Foundation
import NotetakeCore

/// 受け取り箱から渡す、Watchの小片1件
public struct WatchChunkInput: Sendable {
    /// 結果（`WatchChunkOutcome`）を、受け取り箱の1件へ結びつける印
    public var token: String
    public var chunk: WatchChunkMetadata
    public var audioURL: URL
    public var receivedAtMS: Int64

    public init(token: String, chunk: WatchChunkMetadata, audioURL: URL, receivedAtMS: Int64) {
        self.token = token
        self.chunk = chunk
        self.audioURL = audioURL
        self.receivedAtMS = receivedAtMS
    }
}
