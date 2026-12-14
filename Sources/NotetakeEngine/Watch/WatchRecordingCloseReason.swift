import Foundation
import NotetakeCore

public enum WatchRecordingCloseReason: String, Codable, Sendable {
    /// 終わりの印の番号まで全部そろった
    case complete
    /// 印が来ないまま、最後の小片から`WatchRecordingAssembly.timeoutMS`がたった
    case timedOut
}
