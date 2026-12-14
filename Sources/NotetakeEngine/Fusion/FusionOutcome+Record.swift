import Foundation
import NotetakeCore

extension FusionOutcome {
    /// 合成の結果を`layer`（ライブはL2、収録後はL3）の改訂にする。
    /// 不採用でも、理由を残すために改訂を書く（文はL1のまま）
    /// - Parameter liveFallback: 不採用の時に文をL1の代わりにするライブの文（収録後の二段目だけが渡す）。
    ///   使った改訂は`keptDetail`を`live`にする（不採用の理由は`kept`が持つ）。`kept: failed`のmodelの説明は`timed.jsonl`に残らず、
    ///   `candidates.jsonl`だけが持つ（`keptDetail`を倒したことの印に使うため、理由の詳細と両立しない）。`unavailable`では使わない
    ///   （modelが無い端末のライブも合成していないので、倒しても一括認識の文がL1に替わるだけ。
    ///   modelが使えるようになったら合成し直すので、その時まで一括認識の文を残す）
    public func revisionRecord(
        segment: UUID, l1Text: String, layer: Layer = .L2, liveFallback: String? = nil
    ) -> RevisionRecord {
        switch self {
        case .fused(let text, let basis):
            RevisionRecord(segment: segment, layer: layer, text: text, basis: basis.rawValue)
        case .kept(let reason):
            if let liveFallback, usesLiveFallback {
                RevisionRecord(
                    segment: segment, layer: layer, text: liveFallback, kept: reason.recordValue,
                    keptDetail: Self.liveFallbackDetail)
            } else {
                RevisionRecord(
                    segment: segment, layer: layer, text: l1Text, kept: reason.recordValue,
                    keptDetail: reason.recordDetail)
            }
        }
    }

    /// 不採用の時にライブの文へ倒す結果か（採用と、modelが無くて合成していない結果は倒さない）
    public var usesLiveFallback: Bool {
        if case .kept(let reason) = self { return reason != .unavailable }
        return false
    }

    /// 不採用の代わりにライブの文を使った改訂の`keptDetail`
    public static let liveFallbackDetail = "live"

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
