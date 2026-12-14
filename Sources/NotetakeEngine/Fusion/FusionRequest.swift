import Foundation
import NotetakeCore

/// 合成の1回分の入力。
public struct FusionRequest: Sendable {
    public var primary: FusionCandidate
    public var secondaries: [FusionCandidate]
    /// 直前に確定した文（古い順、最大5件）。`FusionWorker`が自分の履歴で上書きする
    public var context: [String]
    public var glossary: [String]

    public init(
        primary: FusionCandidate, secondaries: [FusionCandidate] = [], context: [String] = [],
        glossary: [String] = []
    ) {
        self.primary = primary
        self.secondaries = secondaries
        self.context = context
        self.glossary = glossary
    }
}
