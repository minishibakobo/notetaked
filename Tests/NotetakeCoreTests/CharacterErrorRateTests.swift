import Testing

@testable import NotetakeCore

@Suite struct CharacterErrorRateTests {
    @Test func identicalTextIsZero() {
        #expect(CharacterErrorRate.compute(reference: "今日は晴れ", hypothesis: "今日は晴れ") == 0)
    }

    @Test func substitutionCountsPerCharacter() {
        #expect(CharacterErrorRate.compute(reference: "今日は晴れ", hypothesis: "今日は雨") == 0.4)
    }

    @Test func insertionAndDeletionCount() {
        #expect(CharacterErrorRate.compute(reference: "あいう", hypothesis: "あいうえ") == 1.0 / 3.0)
        #expect(CharacterErrorRate.compute(reference: "あいう", hypothesis: "あう") == 1.0 / 3.0)
    }

    @Test func punctuationAndSpacesAreIgnored() {
        #expect(CharacterErrorRate.compute(reference: "あ、い。", hypothesis: "あい") == 0)
        #expect(CharacterErrorRate.compute(reference: "Omarchy を使う", hypothesis: "Omarchyを使う") == 0)
    }

    @Test func emptyReference() {
        #expect(CharacterErrorRate.compute(reference: "", hypothesis: "") == 0)
        #expect(CharacterErrorRate.compute(reference: "。", hypothesis: "") == 0)
        #expect(CharacterErrorRate.compute(reference: "", hypothesis: "あ") == 1)
    }

    @Test func emptyHypothesisIsAllErrors() {
        #expect(CharacterErrorRate.compute(reference: "あいう", hypothesis: "") == 1)
    }
}
