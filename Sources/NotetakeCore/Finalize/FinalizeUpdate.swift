import Foundation

/// 収録後の確定（L3）の進み具合。`fraction`は段の中の割合（0...1）
public struct FinalizeUpdate: Sendable, Equatable {
    public enum Stage: String, Sendable {
        /// 一段目: 2系統の一括認識と話者分離で、話者付きの`final.md`を書く
        case recognition
        /// 二段目: 発話ごとの合成で`final.md`を書き直す
        case fusion
    }

    public var stage: Stage
    public var fraction: Double
    public var detail: String

    public init(stage: Stage, fraction: Double, detail: String) {
        self.stage = stage
        self.fraction = fraction
        self.detail = detail
    }
}
