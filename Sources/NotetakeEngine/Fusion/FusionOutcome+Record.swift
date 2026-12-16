import Foundation
import NotetakeCore

extension FusionOutcome {
    /// 合成の結果を`layer`（ライブはL2、収録後はL3）の改訂にする。
    /// 不採用でも、理由を残すために改訂を書く。ライブ（L2）は文をL1のままにして`l1Text`を持たせ、
    /// 収録後（L3）は文を持たせない（一段目のまま。ライブの文へ倒す案は、ライブが`.fastResults`で欠けた文を最終へ持ち込むので採らない）
    public func revisionRecord(segment: UUID, l1Text: String, layer: Layer = .L2) -> RevisionRecord {
        switch self {
        case .fused(let text, let basis):
            RevisionRecord(segment: segment, layer: layer, text: text, basis: basis.rawValue)
        case .kept(let reason):
            RevisionRecord(
                segment: segment, layer: layer, text: layer == .L3 ? nil : l1Text, kept: reason.recordValue,
                keptDetail: reason.recordDetail)
        }
    }

    /// `candidates.jsonl`へ残す形
    public var candidateFusion: CandidateFusion {
        switch self {
        case .fused(let text, let basis):
            CandidateFusion(text: text, basis: basis.rawValue)
        case .kept(let reason):
            CandidateFusion(kept: reason.recordValue, keptDetail: reason.recordDetail)
        }
    }

    /// `candidates.jsonl`の結果から戻す。採用でも不採用でもない（空の）結果と、知らない値はnil
    public init?(_ fusion: CandidateFusion) {
        if let text = fusion.text, let basis = fusion.basis.flatMap(FusionReply.Basis.init(rawValue:)) {
            self = .fused(text: text, basis: basis)
        } else if let kept = fusion.kept, let reason = KeptReason(recordValue: kept, detail: fusion.keptDetail) {
            self = .kept(reason: reason)
        } else {
            return nil
        }
    }
}
