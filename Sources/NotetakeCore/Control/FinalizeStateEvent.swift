import Foundation

/// `finalize_state` eventの中身。状態が変わるたびに、serveがappへ送る
public struct FinalizeStateEvent: Codable, Sendable, Equatable {
    public var prefix: String
    public var phase: FinalizePhase
    /// 確定済みの回
    public var run: Int?
    /// 進捗（`running`）または失敗の理由（`failed`、`gaveUp`）
    public var detail: String?
    /// 自動の再試行の予定時刻（epoch ms、`failed`）
    public var retryAt: Int64?

    enum CodingKeys: String, CodingKey {
        case prefix
        case phase
        case run
        case detail
        case retryAt = "retry_at"
    }

    public init(prefix: String, phase: FinalizePhase, run: Int? = nil, detail: String? = nil, retryAt: Int64? = nil) {
        self.prefix = prefix
        self.phase = phase
        self.run = run
        self.detail = detail
        self.retryAt = retryAt
    }
}
