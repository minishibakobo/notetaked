import Foundation

/// 話者分離の調整値。方式ごとに効くものだけが使われる。
/// `minSpeakers`・`maxSpeakers`・`constrainedAssignment`・`mergeCosineSimilarity`は`notetaked eval`の計測用の口で、
/// 本番の既定は使わない（既定はFluidAudioのまま。2026-12-14の測定では何も採らなかった）
public struct DiarizerTuning: Sendable, Equatable {
    /// offline: クラスタリングの併合の距離。大きいほど併合して話者が減る
    public var clusteringThreshold: Double
    /// offline: 人数を指定した時の併合の距離。人数が決まっていれば過分割を距離で抑える必要が無く、
    /// 高い距離は指定した人数に届かない（0.9で3人を指定しても2人）ため、`clusteringThreshold`とは別にする
    public var clusteringThresholdWithSpeakers: Double
    /// offline: VBxの`Fa`。大きいほど声の特徴を信じて話者が増えやすい
    public var vbxFa: Double
    /// offline: embeddingを取る区間の最短。これより短い区間は捨てられる
    public var minSegmentDuration: Double
    /// この秒数より短い区間を捨てる
    public var minDurationOn: Double
    /// この秒数より短い同じ話者の区間の隙間を埋める
    public var minDurationOff: Double
    /// sortformer / lseend: 発話の始まり・終わりと見なす確率
    public var onsetThreshold: Float
    public var offsetThreshold: Float
    /// offline: 話者数の下限・上限。自動で決まった人数が範囲の外にある時だけ効く。nilなら制約しない
    public var minSpeakers: Int?
    public var maxSpeakers: Int?
    /// offline: 同じ小片の中の話者を別々のclusterへ割り当てるか。falseにすると、小片内で複数人が重なる時に
    /// 同じclusterへ寄せられる
    public var constrainedAssignment: Bool
    /// offline: 話者分離の後に、centroid同士のcos類似度がこの値以上の話者を1人へ併合する。nilなら併合しない
    public var mergeCosineSimilarity: Double?

    public init(
        clusteringThreshold: Double = 0.6, clusteringThresholdWithSpeakers: Double = 0.6, vbxFa: Double = 0.07, minSegmentDuration: Double = 1.0,
        minDurationOn: Double = 0, minDurationOff: Double = 0, onsetThreshold: Float = 0.5,
        offsetThreshold: Float = 0.5, minSpeakers: Int? = nil, maxSpeakers: Int? = nil,
        constrainedAssignment: Bool = true, mergeCosineSimilarity: Double? = nil
    ) {
        self.clusteringThreshold = clusteringThreshold
        self.clusteringThresholdWithSpeakers = clusteringThresholdWithSpeakers
        self.vbxFa = vbxFa
        self.minSegmentDuration = minSegmentDuration
        self.minDurationOn = minDurationOn
        self.minDurationOff = minDurationOff
        self.onsetThreshold = onsetThreshold
        self.offsetThreshold = offsetThreshold
        self.minSpeakers = minSpeakers
        self.maxSpeakers = maxSpeakers
        self.constrainedAssignment = constrainedAssignment
        self.mergeCosineSimilarity = mergeCosineSimilarity
    }

    /// FluidAudioの既定そのまま（改修前の値）
    public static let fluidAudioDefault = DiarizerTuning()

    /// 計測で選んだofflineの調整値（`docs/eval/2026-12-11-diarization.md`）。
    /// 過統合（`vbxFa`を上げて直す）と過分割（`clusteringThreshold`を上げて直す）が両立する範囲は狭く、
    /// 全fixtureで人数が合う組は無かった。`clusteringThreshold`は0.85〜0.9で人数が合う数が最大になり、
    /// 0.825で過分割が出るため、その中央。過分割を避ける側へ倒した
    public static let offlineTuned = DiarizerTuning(
        clusteringThreshold: 0.875, clusteringThresholdWithSpeakers: 0.7, vbxFa: 0.3, minSegmentDuration: 0.5)
}
