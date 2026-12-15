import Testing
@testable import NotetakeCore

private func candidate(_ text: String, alternatives: [String] = []) -> FusionCandidate {
    FusionCandidate(engine: .speech, text: text, alternatives: alternatives, startMS: 0, endMS: 1_000)
}

@Test func guardAcceptsPunctuationAndWhitespaceOnlyDifferences() {
    #expect(FabricationGuard.accepts(
        output: "今日は、晴れです。", candidates: [candidate("今日は晴れです")], glossary: []))
    #expect(FabricationGuard.accepts(
        output: "今日は 晴れ です", candidates: [candidate("今日は晴れです")], glossary: []))
}

@Test func guardAcceptsFullWidthAndCaseDifferences() {
    #expect(FabricationGuard.accepts(
        output: "ＡＰＩを使う", candidates: [candidate("apiを使う")], glossary: []))
}

@Test func guardAcceptsDeletionFromCandidate() {
    #expect(FabricationGuard.accepts(
        output: "今日は晴れ", candidates: [candidate("今日は晴れです")], glossary: []))
}

@Test func guardRejectsContentNotInCandidates() {
    #expect(!FabricationGuard.accepts(
        output: "今日は晴れで気温も高い", candidates: [candidate("今日は晴れです")], glossary: []))
}

@Test func guardRejectsTwoCharacterAdditionBecauseItsNgramIsNotInCandidates() {
    #expect(!FabricationGuard.accepts(
        output: "今日は晴れですね", candidates: [candidate("今日は晴れです")], glossary: []))
}

@Test func guardAcceptsContentPresentInAlternatives() {
    #expect(FabricationGuard.accepts(
        output: "今日は晴れですね",
        candidates: [candidate("今日は晴れです", alternatives: ["今日は晴れですね"])],
        glossary: []))
}

@Test func guardAcceptsContentPresentInAnyCandidateEngine() {
    let d = FusionCandidate(engine: .dictation, text: "今日は晴れですね", startMS: 0, endMS: 1_000)
    #expect(FabricationGuard.accepts(
        output: "今日は晴れですね", candidates: [candidate("今日は晴れです"), d], glossary: []))
}

@Test func guardDoesNotJoinNgramsAcrossCandidates() {
    #expect(!FabricationGuard.accepts(
        output: "晴れです曇り", candidates: [candidate("晴れで"), candidate("です曇り")], glossary: []))
}

@Test func guardRejectsGlossaryTermThatReplacesWholeUtterance() {
    #expect(!FabricationGuard.accepts(
        output: "大町", candidates: [candidate("おおまち")], glossary: ["大町"]))
    #expect(!FabricationGuard.accepts(
        output: "notetaked", candidates: [candidate("ノートテイクド")], glossary: ["notetaked"]))
    #expect(!FabricationGuard.accepts(
        output: "notetaked", candidates: [candidate("のーとていくど")], glossary: ["notetaked"]))
    #expect(!FabricationGuard.accepts(
        output: "アクター", candidates: [candidate("えーっと")], glossary: ["アクター"]))
}

@Test func guardDoesNotLetGlossaryTermLaunderSurroundingContent() {
    #expect(!FabricationGuard.accepts(
        output: "大町さんは晴れ", candidates: [candidate("おおまち")], glossary: ["大町"]))
}

@Test func guardRejectsGlossaryTermInsertedIntoUnrelatedCandidate() {
    #expect(!FabricationGuard.accepts(
        output: "今日はアクターは晴れです", candidates: [candidate("今日は晴れです")], glossary: ["アクター"]))
}

@Test func guardRejectsEmptyOutput() {
    #expect(!FabricationGuard.accepts(output: "", candidates: [candidate("あ")], glossary: []))
    #expect(!FabricationGuard.accepts(output: "。 、", candidates: [candidate("あ")], glossary: []))
}

@Test func guardChecksShortOutputAsWholeSubstring() {
    #expect(FabricationGuard.accepts(output: "晴れ", candidates: [candidate("晴れ")], glossary: []))
    #expect(!FabricationGuard.accepts(output: "雨", candidates: [candidate("晴れ")], glossary: []))
}

@Test func guardRejectsSilenceHallucinationExpansion() {
    #expect(!FabricationGuard.accepts(
        output: "田中さん、アクター。", candidates: [candidate("あ")], glossary: ["田中", "アクター"]))
}

@Test func guardAcceptsGlossaryTermReplacingMisheardProperNoun() {
    #expect(FabricationGuard.accepts(
        output: "大町さんが来ました", candidates: [candidate("おおまちさんが来ました")], glossary: ["大町"]))
    #expect(FabricationGuard.accepts(
        output: "notetakedを起動する", candidates: [candidate("のーとていくどを起動する")], glossary: ["notetaked"]))
}

@Test func guardAcceptsGlossaryReplacementFoundOnlyInAlternatives() {
    #expect(FabricationGuard.accepts(
        output: "大町さんが来ました",
        candidates: [candidate("王町さんが来ました", alternatives: ["おおまちさんが来ました"])],
        glossary: ["大町"]))
}

@Test func guardRejectsOutputThatDropsMostOfCandidate() {
    #expect(!FabricationGuard.accepts(
        output: "大町来ました", candidates: [candidate("大町さんが昨日の夜に来ました")], glossary: ["大町"]))
}

@Test func guardRejectsGlossaryTermReplacingExtremelyShortPart() {
    #expect(!FabricationGuard.accepts(output: "アクター", candidates: [candidate("あ")], glossary: ["アクター"]))
}

@Test func guardRejectsReplacementByNonGlossaryText() {
    #expect(!FabricationGuard.accepts(
        output: "佐藤さんが来ました", candidates: [candidate("おおまちさんが来ました")], glossary: ["大町"]))
}

@Test func guardRejectsOutputThatKeepsOnlyAFragmentOfCandidate() {
    #expect(!FabricationGuard.accepts(
        output: "来ました", candidates: [candidate("大町さんが昨日の夜に来ました")], glossary: ["大町"]))
}

@Test func guardAcceptsFillerRemoval() {
    #expect(FabricationGuard.accepts(
        output: "今日は晴れです", candidates: [candidate("えー今日は晴れです")], glossary: []))
}

@Test func guardRejectsGlossaryTermReplacingWholeShortUtterance() {
    for filler in ["あの", "はい", "うん"] {
        #expect(!FabricationGuard.accepts(output: "田中", candidates: [candidate(filler)], glossary: ["田中"]), "\(filler)")
        #expect(!FabricationGuard.accepts(output: "アクター", candidates: [candidate(filler)], glossary: ["アクター"]), "\(filler)")
    }
}

@Test func guardRejectsGlossaryTermReplacingKanjiOrMixedWord() {
    #expect(!FabricationGuard.accepts(
        output: "今日はアクターです", candidates: [candidate("今日は晴れです")], glossary: ["アクター"]))
    #expect(!FabricationGuard.accepts(
        output: "佐藤さんが来ました", candidates: [candidate("田中さんが来ました")], glossary: ["佐藤"]))
}

@Test func guardRejectsPatchworkLongerThanLongestCandidate() {
    let a = FusionCandidate(
        engine: .speech, text: "彼は賛成した", alternatives: ["賛成した反対"], startMS: 0, endMS: 1_000)
    let b = FusionCandidate(engine: .dictation, text: "彼は反対した", startMS: 0, endMS: 1_000)
    #expect(!FabricationGuard.accepts(output: "彼は賛成した反対した", candidates: [a, b], glossary: []))
}

@Test func guardRejectsSwappedWordOrder() {
    #expect(!FabricationGuard.accepts(
        output: "大阪は東京より大きい", candidates: [candidate("東京は大阪より大きい")], glossary: []))
}

@Test func guardRejectsNumbersNotInAnyCandidate() {
    #expect(!FabricationGuard.accepts(output: "-5度です", candidates: [candidate("5度です")], glossary: []))
    #expect(!FabricationGuard.accepts(output: "100円です", candidates: [candidate("1000円です")], glossary: []))
    #expect(!FabricationGuard.accepts(output: "マイナス5度です", candidates: [candidate("5度です")], glossary: []))
    #expect(FabricationGuard.accepts(output: "5度です", candidates: [candidate("5度です")], glossary: []))
    #expect(FabricationGuard.accepts(output: "-5度です", candidates: [candidate("-5度です")], glossary: []))
}

@Test func guardUsesSpeechTextAsLengthFloorBase() {
    let s = FusionCandidate(engine: .speech, text: "今日は晴れです", startMS: 0, endMS: 1_000)
    let d = FusionCandidate(engine: .dictation, text: "晴れ", startMS: 0, endMS: 1_000)
    #expect(!FabricationGuard.accepts(output: "晴れ", candidates: [s, d], glossary: []))
}

@Test func guardRejectsOverlongInputWithoutDiffing() {
    let long = String(repeating: "あ", count: 2_001)
    #expect(!FabricationGuard.accepts(output: long, candidates: [candidate(long)], glossary: ["あ"]))
}

@Test func guardKeptCharacterShareBoundaryForGlossaryReplacement() {
    // 候補10文字のうち3文字（30%）が残る
    #expect(FabricationGuard.accepts(
        output: "notetakedでした", candidates: [candidate("のーとていくどでした")], glossary: ["notetaked"]))
    // 候補9文字のうち2文字（約22%）しか残らない
    #expect(!FabricationGuard.accepts(
        output: "notetakedです", candidates: [candidate("のーとていくどです")], glossary: ["notetaked"]))
}

@Test func guardRejectsSameLengthSpliceThatFlipsAffirmationAndNegation() {
    let s = FusionCandidate(engine: .speech, text: "彼は賛成しました", startMS: 0, endMS: 1_000)
    let d = FusionCandidate(engine: .dictation, text: "彼は反対しません", startMS: 0, endMS: 1_000)
    #expect(!FabricationGuard.accepts(output: "彼は賛成しません", candidates: [s, d], glossary: []))
    #expect(!FabricationGuard.accepts(output: "彼は反対しました", candidates: [s, d], glossary: []))
    #expect(FabricationGuard.accepts(output: "彼は賛成しました", candidates: [s, d], glossary: []))
}

@Test func guardAcceptsMixOfCandidatesSwitchingInsideACommonRun() {
    let s = FusionCandidate(
        engine: .speech, text: "今日は新しい機能を追加しましたあすリリース", startMS: 0, endMS: 1_000)
    let d = FusionCandidate(
        engine: .dictation, text: "きょうは新しい機能を追加しました明日リリース", startMS: 0, endMS: 1_000)
    #expect(FabricationGuard.accepts(
        output: "今日は新しい機能を追加しました明日リリース", candidates: [s, d], glossary: []))
}

// 削りすぎ検査（話した内容が消える出力を通さない）

private let longSentence = "今朝は少し早く目が覚めたので、コーヒーを淹れてから、昨日の打ち合わせの内容を整理することにしました。まず、録音した音声を文字に起こして、誰がどの話題について話したのかを確認します。次に、決まったことと、まだ決まっていないことを分けて、それぞれの担当者と期限を書き出します。"

@Test func guardRejectsOutputThatDropsAWholeSentenceFromTheMiddleOfALongCandidate() {
    let dropped = longSentence.replacingOccurrences(
        of: "まず、録音した音声を文字に起こして、誰がどの話題について話したのかを確認します。", with: "")
    #expect(!FabricationGuard.accepts(output: dropped, candidates: [candidate(longSentence)], glossary: []))
}

@Test func guardRejectsOutputThatDropsTheSecondHalfOfACandidate() {
    let firstHalf = String(longSentence.prefix(longSentence.count / 2))
    #expect(!FabricationGuard.accepts(output: firstHalf, candidates: [candidate(longSentence)], glossary: []))
}

@Test func guardAcceptsOutputThatOnlyAddsPunctuationToALongCandidate() {
    let bare = longSentence.filter { !"、。".contains($0) }
    #expect(FabricationGuard.accepts(output: longSentence, candidates: [candidate(bare)], glossary: []))
    #expect(FabricationGuard.accepts(output: bare, candidates: [candidate(longSentence)], glossary: []))
}

@Test func guardAcceptsASingleGlossaryReplacementInALongCandidate() {
    let heard = longSentence.replacingOccurrences(of: "打ち合わせ", with: "あうちあわせ")
    #expect(FabricationGuard.accepts(
        output: longSentence.replacingOccurrences(of: "打ち合わせ", with: "ウチアワセ"),
        candidates: [candidate(heard)], glossary: ["ウチアワセ"]))
}

@Test func guardAcceptsASwitchToTheOtherCandidateEvenIfTheFirstOneIsFarFromIt() {
    let s = FusionCandidate(engine: .speech, text: "ネタテイクの動作を確認しました", startMS: 0, endMS: 1_000)
    let d = FusionCandidate(engine: .dictation, text: "notetakedの動作を確認しました", startMS: 0, endMS: 1_000)
    #expect(FabricationGuard.accepts(output: "notetakedの動作を確認しました", candidates: [s, d], glossary: ["notetaked"]))
}

@Test func guardAllowsUpToTwoUnexplainedDeletionsInAShortCandidateButNotThree() {
    #expect(FabricationGuard.accepts(output: "今日は晴れです", candidates: [candidate("えー今日は晴れです")], glossary: []))
    #expect(!FabricationGuard.accepts(output: "晴れです", candidates: [candidate("えー今日は晴れです")], glossary: []))
}

// 用語集の置き換えの元にする候補にも、Sの70%の長さの下限を効かせる

private let halfHeardS = "じゃあこちらの時間は皆さんにお任せしますね。み耳参加してます。またなかったら振ってください。"
private let halfHeardD = "じゃあこちらの時間は皆さんにお任せしますね"

@Test func guardRejectsFirstHalfOnlyDictationEvenWhenGlossaryIsNotEmpty() {
    let s = FusionCandidate(engine: .speech, text: halfHeardS, startMS: 0, endMS: 1_000)
    let d = FusionCandidate(engine: .dictation, text: halfHeardD, startMS: 0, endMS: 1_000)
    #expect(!FabricationGuard.accepts(output: "じゃあこちらの時間は皆さんにお任せしますね。", candidates: [s, d], glossary: ["bash"]))
}

@Test func guardAcceptsGlossaryReplacementOfSpeechTextThatShortensItBelowTheFloor() {
    #expect(FabricationGuard.accepts(
        output: "APIを使う", candidates: [candidate("えーぴーあいを使う")], glossary: ["API"]))
}

@Test func guardRejectsGlossaryReplacementBuiltOnAFirstHalfOnlyDictation() {
    let s = FusionCandidate(
        engine: .speech, text: "おおまちさんにお任せしますね。またなかったら振ってください。ほかの件もお願いします。",
        startMS: 0, endMS: 1_000)
    let d = FusionCandidate(engine: .dictation, text: "おおまちさんにお任せしますね", startMS: 0, endMS: 1_000)
    #expect(!FabricationGuard.accepts(output: "大町さんにお任せしますね", candidates: [s, d], glossary: ["大町"]))
}
