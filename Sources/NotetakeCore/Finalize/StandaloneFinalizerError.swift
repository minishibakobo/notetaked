import Foundation

public enum StandaloneFinalizerError: Error, CustomStringConvertible, Equatable {
    case sessionInfoMissing(String)
    case resultMissing(String)
    case resultMismatch(expected: Int, actual: Int?)
    /// 収録がまだ開いている（Watchの小片が届き続ける・マイクで収録中）。閉じた時に通常の経路で確定するので、今は行わない
    case recordingOpen(String)

    public var description: String {
        switch self {
        case .sessionInfoMissing(let prefix): return "\(prefix)の生音声の記録（session.json）がありません"
        case .resultMissing(let prefix): return "\(prefix)の一段目の結果（finalize.json）がありません"
        case .resultMismatch(let expected, let actual):
            return "確定処理の結果の回が合いません（期待 \(expected)、結果 \(actual.map(String.init) ?? "なし")）"
        case .recordingOpen(let prefix): return "\(prefix)はまだ収録が開いているため、確定を見送ります"
        }
    }
}
