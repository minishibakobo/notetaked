import Foundation

/// 仕事の終わり方から、画面へ出す確定の状態と知らせを決める。本文は含めない
public enum FinalizeOutcomePolicy {
    public struct Display: Equatable, Sendable {
        public var state: FinalizeStateEvent?
        /// 確定の後に残る知らせ
        public var message: String?
    }

    public static func completed(prefix: String) -> FinalizeStateEvent {
        FinalizeStateEvent(prefix: prefix, phase: .finalized)
    }

    /// 収録が開いていて見送った。状態を出さず、閉じた時に確定する
    public static func skipped() -> Display {
        Display(state: nil, message: nil)
    }

    /// 継続の打ち切り。順番待ちへ戻すので`waiting`
    public static func interrupted(prefix: String) -> Display {
        Display(
            state: FinalizeStateEvent(prefix: prefix, phase: .waiting),
            message: "確定を中断しました。アプリを開くと続きから行います")
    }

    /// 失敗。一段目が済んでいれば確定済みの文のまま残し、次の起動の回復が二段目を続きから合成する
    public static func failed(prefix: String, firstStageDone: Bool, error: String) -> Display {
        if firstStageDone {
            return Display(
                state: FinalizeStateEvent(prefix: prefix, phase: .finalized),
                message: "合成に失敗しました。確定済みの文のまま残し、次の起動で続きから合成します")
        }
        return Display(state: FinalizeStateEvent(prefix: prefix, phase: .failed, detail: error), message: nil)
    }

    /// 手動の確定し直しの失敗の後。確定済みの回があればそれを残し、無ければ諦めた扱い
    public static func afterManualFailure(prefix: String, latestFinalizedRun: Int?, error: String) -> FinalizeStateEvent {
        if let latestFinalizedRun {
            return FinalizeStateEvent(prefix: prefix, phase: .finalized, run: latestFinalizedRun)
        }
        return gaveUp(prefix: prefix, error: error)
    }

    /// 自動の再試行を使い切った、または手動の確定し直しが実らなかった収録の状態
    public static func gaveUp(prefix: String, error: String) -> FinalizeStateEvent {
        FinalizeStateEvent(prefix: prefix, phase: .gaveUp, detail: error)
    }

    /// 自動の再試行の待ちに入った収録の状態。`retryAt`（epoch ms）に再試行する
    public static func retrying(prefix: String, error: String, retryAt: Int64) -> FinalizeStateEvent {
        FinalizeStateEvent(prefix: prefix, phase: .failed, detail: error, retryAt: retryAt)
    }
}
