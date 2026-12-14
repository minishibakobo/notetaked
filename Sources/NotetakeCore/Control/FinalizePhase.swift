import Foundation

/// 収録ごとの確定処理の状態
public enum FinalizePhase: String, Codable, Sendable {
    /// 順番待ち
    case waiting
    case running
    case finalized
    /// 失敗した。`retryAt`に自動で再試行する
    case failed
    /// 自動の再試行を使い切った。手動の確定し直しはできる
    case gaveUp
}
