import Foundation

/// 一段目と二段目をまとめた、1件の確定の全体の進み具合（iPhone appの表示）
public enum FinalizeOverallProgress {
    /// 一段目の割合の上限。二段目が残っているかは一段目が済むまで分からないので、全体の6割を一段目に割り当てる
    public static let firstStageShare = 0.6

    /// 仕事を始めた時の割合。二段目だけの仕事は一段目の分が済んでいる
    public static func start(of kind: FinalizeJobKind) -> Double {
        kind == .fuseOnly ? firstStageShare : 0
    }

    public static func fraction(of update: FinalizeUpdate, kind: FinalizeJobKind) -> Double {
        switch update.stage {
        case .recognition: return update.fraction * (kind == .fuseOnly ? 0 : firstStageShare)
        case .fusion: return firstStageShare + update.fraction * (1 - firstStageShare)
        }
    }

    public static func label(of update: FinalizeUpdate) -> String {
        update.stage == .recognition ? "一段目 \(update.detail)" : "二段目 \(update.detail)"
    }
}
