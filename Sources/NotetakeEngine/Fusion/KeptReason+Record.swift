import Foundation
import NotetakeCore

extension KeptReason {
    /// `timed.jsonl`の`kept`の値。case名だけで、`failed`の説明は`keptDetail`に分ける
    public var recordValue: String {
        switch self {
        case .unavailable: "unavailable"
        case .failed: "failed"
        case .rejected: "rejected"
        case .dropped: "dropped"
        case .skipped: "skipped"
        }
    }

    /// `recordValue`に添える補足。`failed`のmodelの説明だけ
    public var recordDetail: String? {
        if case .failed(let description) = self { description } else { nil }
    }

    /// `recordValue` / `recordDetail`から戻す。知らない値ならnil
    public init?(recordValue: String, detail: String?) {
        switch recordValue {
        case "unavailable": self = .unavailable
        case "failed": self = .failed(detail ?? "")
        case "rejected": self = .rejected
        case "dropped": self = .dropped
        case "skipped": self = .skipped
        default: return nil
        }
    }
}
