import Foundation

/// 合成の入力になる、1系統の認識結果。時刻は`SpeechTranscriber`の`audioTimeRange`に揃えたms。
public struct FusionCandidate: Codable, Sendable, Equatable {
    public enum Engine: String, Codable, Sendable {
        case speech
        case dictation
    }

    public var engine: Engine
    public var text: String
    public var alternatives: [String]
    public var startMS: Int64
    public var endMS: Int64
    public var confidence: Double?

    public init(
        engine: Engine,
        text: String,
        alternatives: [String] = [],
        startMS: Int64,
        endMS: Int64,
        confidence: Double? = nil
    ) {
        self.engine = engine
        self.text = text
        self.alternatives = alternatives
        self.startMS = startMS
        self.endMS = endMS
        self.confidence = confidence
    }

    /// 半開区間`[startMS, endMS)`が1msでも重なるか。
    func overlaps(_ other: FusionCandidate) -> Bool {
        overlapMS(with: other) > 0
    }

    func overlapMS(with other: FusionCandidate) -> Int64 {
        max(0, min(endMS, other.endMS) - max(startMS, other.startMS))
    }

    /// `secondary`の長さの`minimumPercent`%以上がこの候補に重なるか。重なりが短い方の半分以上で足りる`belongs`と違い、
    /// 長い`secondary`がこの候補を丸ごと覆うだけでは組にしない。2つの句にまたがるDを付けると、
    /// 合成がDの全文を出して、もう一方の句の内容と重複するため（半分以上では、6割が入る句に付いたDの全文が重複した）
    static let secondaryInsidePercent: Int64 = 80

    func containsAlmostAllOf(_ secondary: FusionCandidate) -> Bool {
        let overlap = overlapMS(with: secondary)
        return overlap > 0 && overlap * 100 >= (secondary.endMS - secondary.startMS) * Self.secondaryInsidePercent
    }

    /// 組にしてよいか。重なりが短い方の長さの半分以上（1msだけ重なる別の発話を組にしない）。
    func belongs(with other: FusionCandidate) -> Bool {
        let overlap = overlapMS(with: other)
        let shorter = min(endMS - startMS, other.endMS - other.startMS)
        return overlap > 0 && overlap * 2 >= shorter
    }
}
