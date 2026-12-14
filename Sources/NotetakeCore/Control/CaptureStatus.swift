import Foundation

/// statusイベントでappへ伝える、sourceごとの取り込みの状態
public struct CaptureStatus: Codable, Sendable, Equatable {
    public var source: Source
    public var state: CaptureSourceState
    /// `retrying`の理由
    public var reason: String?
    /// 実状態にある直近の書き込みや変換の失敗。治れば消えるので、appはこれの有無で表示を出し入れする
    public var lastError: String?

    enum CodingKeys: String, CodingKey {
        case source
        case state
        case reason
        case lastError = "last_error"
    }

    public init(source: Source, state: CaptureSourceState, reason: String? = nil, lastError: String? = nil) {
        self.source = source
        self.state = state
        self.reason = reason
        self.lastError = lastError
    }
}
