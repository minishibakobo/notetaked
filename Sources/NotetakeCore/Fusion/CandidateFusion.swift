import Foundation

/// `candidates.jsonl`の1行に残す、合成の結果。`NotetakeCore`は合成のmodelを持つEngineをimportできないため、
/// Engineの`FusionOutcome`とは別の値型で持ち、Engine側が相互に直す。
/// `kept`はcase名だけで、`failed`のmodelの説明は`keptDetail`に分ける（`RevisionRecord`と同じ）
public struct CandidateFusion: Codable, Sendable, Equatable {
    /// 合成した文。不採用ならnil
    public var text: String?
    /// 合成が土台にした候補（`speech` / `dictation` / `mixed`）。不採用ならnil
    public var basis: String?
    /// 不採用にして確定文を残した理由（`unavailable` / `failed` / `rejected` / `dropped` / `skipped`）。採用ならnil
    public var kept: String?
    public var keptDetail: String?

    public init(text: String? = nil, basis: String? = nil, kept: String? = nil, keptDetail: String? = nil) {
        self.text = text
        self.basis = basis
        self.kept = kept
        self.keptDetail = keptDetail
    }

    /// modelが無くて合成できなかった結果。modelが使えるようになったら合成し直す
    public var isUnavailable: Bool { kept == "unavailable" }

    enum CodingKeys: String, CodingKey {
        case text
        case basis
        case kept
        case keptDetail = "kept_detail"
    }
}
