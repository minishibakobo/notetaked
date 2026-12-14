import Foundation

/// WatchがiPhoneを背面で起こす`sendMessage`の辞書。音声や可変長の値は載せない（合図と小片の識別だけ）。
/// 小片・記録のmetadataやreplyと取り違えないよう、`kind`が`"wake"`の時だけ読む
public struct WatchWakeMessage: Sendable, Equatable {
    public var device: String
    public var session: String
    /// 閉じた小片のindex
    public var index: Int
    public var sentAtMS: Int64

    public init(device: String, session: String, index: Int, sentAtMS: Int64) {
        self.device = device
        self.session = session
        self.index = index
        self.sentAtMS = sentAtMS
    }

    public var message: [String: Any] {
        [
            "kind": "wake",
            "device": device,
            "session": session,
            "index": index,
            "sent_at_ms": sentAtMS,
        ]
    }

    public init?(message: [String: Any]) {
        guard
            message["kind"] as? String == "wake",
            let device = message["device"] as? String,
            let session = message["session"] as? String,
            let index = WireNumber.int64(message["index"]),
            let sentAtMS = WireNumber.int64(message["sent_at_ms"])
        else {
            return nil
        }
        self.init(device: device, session: session, index: Int(index), sentAtMS: sentAtMS)
    }
}
