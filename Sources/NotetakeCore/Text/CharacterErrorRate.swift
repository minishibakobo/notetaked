import Foundation

/// 文字起こしの正しさを測る文字誤り率。層の改修前後を同じ物差しで比べるために使う
public enum CharacterErrorRate {
    /// `TextSimilarity.normalized`で空白・句読点・記号を除いた後の、文字単位のLevenshtein距離 / 正解の文字数。
    /// 正解が空なら、仮説も空で0、仮説が非空で1（0で割らないための取り決め）
    public static func compute(reference: String, hypothesis: String) -> Double {
        let ref = Array(TextSimilarity.normalized(reference))
        let hyp = Array(TextSimilarity.normalized(hypothesis))
        if ref.isEmpty { return hyp.isEmpty ? 0 : 1 }
        return Double(distance(ref, hyp)) / Double(ref.count)
    }

    private static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                let substitution = previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1)
                current[j] = Swift.min(substitution, previous[j] + 1, current[j - 1] + 1)
            }
            previous = current
        }
        return previous[b.count]
    }
}
