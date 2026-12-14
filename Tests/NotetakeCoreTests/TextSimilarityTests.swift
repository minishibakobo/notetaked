import Foundation
import Testing
@testable import NotetakeCore

@Test func normalizedRemovesPunctuationAndWidth() {
    #expect(TextSimilarity.normalized("こんにちは、世界！　ＡＢＣ 123") == "こんにちは世界ABC123")
}

@Test func normalizedRemovesSymbols() {
    #expect(TextSimilarity.normalized("価格は¥100♪") == "価格は100")
}
