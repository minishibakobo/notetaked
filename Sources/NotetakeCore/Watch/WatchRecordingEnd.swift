import Foundation

/// Watchが停止時に`transferFile`で送る、収録の終わりの印。`lastIndex`は閉じた最後の小片の番号。
/// 小片と同じ待ち行列で届くので、iPhoneが近くに無い間は後でまとめて届く
public struct WatchRecordingEnd: Sendable, Equatable {
    public var session: String
    public var lastIndex: Int
    public var device: String

    public init(session: String, lastIndex: Int, device: String) {
        self.session = session
        self.lastIndex = lastIndex
        self.device = device
    }

    /// `kind`が`end`で、必須の3項目の型が合う時だけ
    public init?(metadata: [String: Any]) {
        guard
            WatchTransferKind.of(metadata) == .end,
            let session = metadata["session"] as? String,
            let lastIndex = metadata["last_index"] as? Int, lastIndex >= 0,
            let device = metadata["device"] as? String
        else {
            return nil
        }
        self.session = session
        self.lastIndex = lastIndex
        self.device = device
    }

    public var metadata: [String: Any] {
        ["kind": "end", "session": session, "last_index": lastIndex, "device": device]
    }

    /// 印の中身を運ぶ小さなfileの名前。Watchの小片（`<session>-<index>.m4a`）と区別する
    public var fileName: String { "\(session).endmark" }
}
