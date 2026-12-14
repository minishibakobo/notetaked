import Foundation

/// 順番待ちから取り出した仕事の終わり方
public enum FinalizeJobOutcome: Equatable, Sendable {
    case completed
    case failed
    /// 継続が打ち切られた。順番待ちの先頭へ戻す仕事（一段目が済んでいれば二段目だけ）
    case interrupted(resume: FinalizeJob)
    /// 収録がまだ開いていて確定を見送った。閉じた時に通常の経路で順番待ちへ入る
    case skipped(FinalizeJob)
}
