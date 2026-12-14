import Foundation

/// 記録ファイル（JSON Lines）を`transferFile`で送る時のmetadata。
/// keyは`kind`, `device`, `created_at_ms`。小片のmetadataとして読めてはならない
public struct WatchObsFileMetadata: Sendable, Equatable {
    public var device: String
    public var createdAtMS: Int64

    public init(device: String, createdAtMS: Int64) {
        self.device = device
        self.createdAtMS = createdAtMS
    }

    /// 型が合わなければnil（`created_at_ms`はNSNumber/Int/Int64/Doubleを許容）
    public init?(metadata: [String: Any]) {
        guard
            WatchTransferKind.of(metadata) == .obs,
            let device = metadata["device"] as? String,
            let createdAtMS = Self.int64Value(metadata["created_at_ms"])
        else {
            return nil
        }
        self.device = device
        self.createdAtMS = createdAtMS
    }

    public var metadata: [String: Any] {
        [
            "kind": "obs",
            "device": device,
            "created_at_ms": createdAtMS,
        ]
    }

    public var fileName: String {
        "\(device)-\(createdAtMS).jsonl"
    }

    private static func int64Value(_ any: Any?) -> Int64? {
        switch any {
        case let value as Int64:
            return value
        case let value as Int:
            return Int64(value)
        case let value as Double:
            return Int64(exactly: value)
        case let value as NSNumber:
            return value.int64Value
        default:
            return nil
        }
    }
}
