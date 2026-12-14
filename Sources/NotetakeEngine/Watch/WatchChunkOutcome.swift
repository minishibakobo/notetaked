import Foundation
import NotetakeCore

/// 小片1件の扱いの結果。受け取り箱は、`processed`と`discarded`で消し、`failed`で試行を数え、`retryLater`は残す
public enum WatchChunkOutcome: Sendable, Hashable {
    /// 生音声へ足し、ライブの層へ流した
    case processed
    /// 流さずに捨てる（重複・収録を閉じた後に届いた小片・空の小片）
    case discarded(String)
    /// 環境の事情（認識の資材が無いなど）で始められなかった。試行に数えず、後で試し直す
    case retryLater(String)
    /// この小片の処理に失敗した。試行に数える
    case failed(String)
}
