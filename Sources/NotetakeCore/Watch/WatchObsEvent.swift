import Foundation

/// Watch側で起きた出来事の種類。rawValueはsnake_case（記録の`event`に出る）
public enum WatchObsEvent: String, Codable, Sendable {
    case launched
    case scenePhase = "scene_phase"
    case started
    case startFailed = "start_failed"
    case stopped
    case halted
    case interruptionBegan = "interruption_began"
    case interruptionEnded = "interruption_ended"
    case configurationChanged = "configuration_changed"
    case mediaServicesReset = "media_services_reset"
    case chunkClosed = "chunk_closed"
    case writeFailed = "write_failed"
    case transferFinished = "transfer_finished"
    case transferFailed = "transfer_failed"
    case tapQueue = "tap_queue"
    case queueOverflow = "queue_overflow"
    case chunkDropped = "chunk_dropped"
    /// 連続録音の上限で自動停止した。`haltReason: .autoStopped`の1行だけを書き、同じ時刻の`halted`は書かない。
    /// iPhoneは「停止（理由は自動停止）」として読む
    case autoStopped = "auto_stopped"
    /// iPhoneを起こす合図の失敗の連続の最初。Watchが書き、iPhoneは読むだけで状態を変えない
    case wakeFailed = "wake_failed"
    case wakeRecovered = "wake_recovered"
}
