import Foundation

/// iPhoneが合図へ返す辞書
public struct WatchWakeReply: Sendable, Equatable {
    public var receivedAtMS: Int64

    public init(receivedAtMS: Int64) {
        self.receivedAtMS = receivedAtMS
    }

    public var message: [String: Any] {
        ["kind": "wake_reply", "received_at_ms": receivedAtMS]
    }

    public init?(message: [String: Any]) {
        guard
            message["kind"] as? String == "wake_reply",
            let receivedAtMS = WireNumber.int64(message["received_at_ms"])
        else {
            return nil
        }
        self.init(receivedAtMS: receivedAtMS)
    }
}
