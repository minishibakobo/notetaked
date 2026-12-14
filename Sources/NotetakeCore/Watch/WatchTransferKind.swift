import Foundation

/// `transferFile`の中身の種類。旧形式の小片のmetadataには`kind`が無い
public enum WatchTransferKind: Sendable, Equatable {
    case chunk
    case obs
    /// 収録の終わりの印（`WatchRecordingEnd`）
    case end

    public static func of(_ metadata: [String: Any]) -> WatchTransferKind {
        switch metadata["kind"] as? String {
        case "obs": return .obs
        case "end": return .end
        default: return .chunk
        }
    }
}
