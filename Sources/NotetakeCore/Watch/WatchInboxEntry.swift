import Foundation

/// iPhoneの受け取り箱にある小片1件のsidecar。音声（`<id>.m4a`）と対で保存し、処理が済むまで消さない
public struct WatchInboxEntry: Codable, Sendable, Equatable {
    public static let maxAttempts = 3

    /// 受信時のUUID
    public var id: String
    /// contractsの`WatchChunkMetadata.encodedJSON()`
    public var metadataJSON: String
    public var receivedAtMS: Int64
    public var attempts: Int

    public init(id: String, metadataJSON: String, receivedAtMS: Int64, attempts: Int) {
        self.id = id
        self.metadataJSON = metadataJSON
        self.receivedAtMS = receivedAtMS
        self.attempts = attempts
    }

    public var metadata: WatchChunkMetadata? { WatchChunkMetadata(json: metadataJSON) }

    public var isExhausted: Bool { attempts >= Self.maxAttempts }

    private enum CodingKeys: String, CodingKey {
        case id
        case metadataJSON = "metadata_json"
        case receivedAtMS = "received_at_ms"
        case attempts
    }
}
