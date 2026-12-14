import Foundation

public enum TextSimilarity {
    /// NFKC正規化（precomposedStringWithCompatibilityMapping）後、isWhitespace / isPunctuation / isSymbolのCharacterを除去
    public static func normalized(_ s: String) -> String {
        let folded = s.precomposedStringWithCompatibilityMapping
        return String(folded.filter { !($0.isWhitespace || $0.isPunctuation || $0.isSymbol) })
    }
}
