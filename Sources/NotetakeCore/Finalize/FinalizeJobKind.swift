import Foundation

/// 収録後の確定の仕事の種類（iPhone appの順番待ちが持つ）
public enum FinalizeJobKind: Equatable, Sendable {
    /// 一段目（認識と話者分離）から二段目まで
    case full
    /// `finalize.json`が既にあり、取り込みから二段目まで
    case importOnly
    /// 一段目が済んでいて、二段目だけが残っている
    case fuseOnly

    /// 継続が打ち切られた仕事を順番待ちへ戻す時の種類。一段目が済んでいれば二段目だけに絞る
    /// （戻した先が元の種類のままだと、前面に戻るたびに数分かかる一段目を新しい回として行い直し、二段目へ届かない）
    public func afterInterruption(firstStageDone: Bool) -> FinalizeJobKind {
        firstStageDone ? .fuseOnly : self
    }
}
