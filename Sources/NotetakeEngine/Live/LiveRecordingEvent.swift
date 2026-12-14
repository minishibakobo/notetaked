import Foundation
import NotetakeCore

/// 収録中の表示へ送る出来事
public enum LiveRecordingEvent: Sendable {
    /// L0（暫定）
    case volatile(source: Source, text: String)
    /// L1の確定と、L2で文が変わった時の同じidの再送。`Utterance.l1Text`があれば直した発話
    case utterance(Utterance)
    case log(String)
    /// 以後の発話が出なくなる失敗など、利用者へ見せる失敗。`operation`で、同じ操作の失敗と回復を結べる
    case error(LiveFailure)
    /// `error`で伝えた操作が戻った。同じ失敗が続く間は、戻った時に1度だけ
    case recovered(LiveOperation)
}
