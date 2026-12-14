import Foundation
import NotetakeCore

/// 合成を残さず確定文のまま（L1）にした理由
public enum KeptReason: Sendable, Equatable {
    /// modelが無い（Apple Intelligenceが無効）
    case unavailable
    /// modelが投げた。guardrail違反も含む
    case failed(String)
    /// 出力が候補に無い内容を足していた（作りすぎ検査で不採用）
    case rejected
    /// 待ち行列が溢れて古いものから諦めた
    case dropped
    /// 候補が空か1文字だけで、modelを呼ばなかった
    case skipped
}
