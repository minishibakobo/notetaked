import Foundation
import NotetakeCore

/// 合成の出力。`@Generable`は`FoundationModelFuser`の内側に閉じ込め、偽のmodelが作りやすいふつうの型にしてある。
public struct FusionReply: Sendable, Equatable {
    /// 出力の文が、どの候補を土台にしたか
    public enum Basis: String, Sendable, Equatable {
        case speech
        case dictation
        case mixed
    }

    public var text: String
    public var basis: Basis

    public init(text: String, basis: Basis) {
        self.text = text
        self.basis = basis
    }
}
