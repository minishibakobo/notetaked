import Foundation

public enum VoiceSimilarity {
    /// 声の特徴（centroid）同士のcosine類似度。次元が違う、空、零ベクトルは0
    public static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot = 0.0
        var lhsNorm = 0.0
        var rhsNorm = 0.0
        for index in lhs.indices {
            let x = Double(lhs[index])
            let y = Double(rhs[index])
            dot += x * y
            lhsNorm += x * x
            rhsNorm += y * y
        }
        guard lhsNorm > 0, rhsNorm > 0 else { return 0 }
        return dot / (lhsNorm.squareRoot() * rhsNorm.squareRoot())
    }
}

public struct SpeakerMatch: Equatable, Sendable {
    public var current: String
    public var previous: String
    public var similarity: Double

    public init(current: String, previous: String, similarity: Double) {
        self.current = current
        self.previous = previous
        self.similarity = similarity
    }
}
