import Foundation
import Testing
@testable import NotetakeCore

private func segment(
    _ id: UUID = UUID(), text: String, start: Int64, end: Int64, device: String = "mac1", source: Source = .mic,
    final run: Int? = nil, offset: Int64 = 0
) -> Segment {
    Segment(
        id: id, session: "s", seq: 1, device: device, deviceName: "m", owner: "o", platform: .mac, source: source,
        input: .test, start: start, end: end, text: text, clockOffsetMS: offset, pass: run == nil ? nil : .final,
        run: run)
}

private func records(
    live: [Segment], finals: [Segment], revisions: [RevisionRecord] = [], device: String = "mac1"
) -> [Record] {
    live.map(Record.segment) + revisions.map(Record.revision) + finals.map(Record.segment)
        + [.finalized(FinalizedRecord(run: 1, device: device, sources: [.mic, .system]))]
}

@Test func aFinalUtteranceTakesTheLiveL2SentenceThatCoversItOneToOne() {
    let live = segment(text: "ライブ", start: 1_000, end: 3_000)
    let final = segment(text: "確定", start: 1_100, end: 2_900, final: 1)
    let l2 = RevisionRecord(segment: live.id, layer: .L2, text: "ライブ（合成）", basis: "mixed")

    let matches = StageTwoPlan.liveMatches(records: records(live: [live], finals: [final], revisions: [l2]))

    #expect(matches[final.id] == StageTwoPlan.LiveMatch(text: "ライブ（合成）", segments: [live.id]))
}

@Test func aFinalUtteranceConcatenatesSeveralLiveSentencesInOrder() {
    let second = segment(text: "二つ目です。", start: 3_000, end: 5_000)
    let first = segment(text: "一つ目です。", start: 1_000, end: 3_000)
    let final = segment(text: "確定", start: 1_000, end: 5_000, final: 1)

    let matches = StageTwoPlan.liveMatches(records: records(live: [second, first], finals: [final]))

    #expect(matches[final.id] == StageTwoPlan.LiveMatch(text: "一つ目です。二つ目です。", segments: [first.id, second.id]))
}

@Test func aLiveSentenceSplitAcrossTwoFinalsMatchesNeitherOfThem() {
    let live = segment(text: "長いライブの文", start: 1_000, end: 7_000)
    let a = segment(text: "前半", start: 1_000, end: 4_000, final: 1)
    let b = segment(text: "後半", start: 4_000, end: 7_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [a, b])).isEmpty)
}

@Test func aLiveSentenceThatOnlyBarelyTouchesTheNextFinalStillMatchesItsOwn() {
    let live = segment(text: "ライブ", start: 1_000, end: 4_100)
    let a = segment(text: "前", start: 1_000, end: 4_000, final: 1)
    let b = segment(text: "後", start: 4_000, end: 9_000, final: 1)

    let matches = StageTwoPlan.liveMatches(records: records(live: [live], finals: [a, b]))

    #expect(matches[a.id]?.text == "ライブ")
    #expect(matches[b.id] == nil)
}

@Test func aLiveSentenceThatCoversOnlyAPartOfTheFinalDoesNotMatch() {
    let live = segment(text: "ライブ", start: 1_000, end: 3_000)
    let final = segment(text: "確定", start: 1_000, end: 9_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [final])).isEmpty)
}

@Test func aLiveSentenceMuchLongerThanTheFinalDoesNotMatch() {
    let live = segment(text: "ライブ", start: 1_000, end: 9_000)
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [final])).isEmpty)
}

@Test func liveSentencesOfAnotherSourceDoNotMatch() {
    let live = segment(text: "ライブ", start: 1_000, end: 3_000, source: .system)
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [final])).isEmpty)
}

@Test func liveSentencesOfAnotherDeviceDoNotMatch() {
    let live = segment(text: "ライブ", start: 1_000, end: 3_000, device: "phone1")
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [final])).isEmpty)
}

@Test func aRecordingWithoutLiveSentencesHasNoMatch() {
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [], finals: [final])).isEmpty)
}

@Test func theLiveL1SentenceIsUsedUntilItsL2RevisionArrives() {
    let live = segment(text: "ライブのL1", start: 1_000, end: 3_000)
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)

    let matches = StageTwoPlan.liveMatches(records: records(live: [live], finals: [final]))

    #expect(matches[final.id]?.text == "ライブのL1")
}

@Test func aKeptL2RevisionStillGivesItsSentenceWhichIsTheL1Text() {
    let live = segment(text: "ライブのL1", start: 1_000, end: 3_000)
    let final = segment(text: "確定", start: 1_000, end: 3_000, final: 1)
    let kept = RevisionRecord(segment: live.id, layer: .L2, text: "ライブのL1", kept: "rejected")

    let matches = StageTwoPlan.liveMatches(records: records(live: [live], finals: [final], revisions: [kept]))

    #expect(matches[final.id]?.text == "ライブのL1")
}

@Test func timesAreComparedOnTheWallClockWithTheClockOffset() {
    let live = segment(text: "ライブ", start: 0, end: 2_000, offset: 10_000)
    let final = segment(text: "確定", start: 10_000, end: 12_000, final: 1)

    #expect(StageTwoPlan.liveMatches(records: records(live: [live], finals: [final]))[final.id]?.text == "ライブ")
}

@Test func finalsOutsideTheLatestRunAreNotMatched() {
    let live = segment(text: "ライブ", start: 1_000, end: 3_000)
    let stale = segment(text: "古い確定", start: 1_000, end: 3_000, final: 1)
    let current = segment(text: "新しい確定", start: 1_000, end: 3_000, final: 2)
    let all =
        [Record.segment(live), .segment(stale), .finalized(FinalizedRecord(run: 1, device: "mac1", sources: [.mic])),
         .segment(current), .finalized(FinalizedRecord(run: 2, device: "mac1", sources: [.mic]))]

    let matches = StageTwoPlan.liveMatches(records: all)

    #expect(matches[stale.id] == nil)
    #expect(matches[current.id]?.text == "ライブ")
}

@Test func asciiWordsOfConcatenatedLiveSentencesAreSeparatedByASpace() {
    let spans = [StageTwoPlan.Span(start: 0, end: 1_000)]
    let lives = [
        StageTwoPlan.LiveSentence(span: .init(start: 0, end: 500), text: "hello"),
        StageTwoPlan.LiveSentence(span: .init(start: 500, end: 1_000), text: "world"),
    ]

    #expect(StageTwoPlan.liveSentences(finals: spans, lives: lives) == [0: "hello world"])
}

@Test func blankLiveSentencesAreIgnoredAndDoNotBlockAMatch() {
    let spans = [StageTwoPlan.Span(start: 0, end: 1_000)]
    let lives = [
        StageTwoPlan.LiveSentence(span: .init(start: 0, end: 1_000), text: "あ"),
        StageTwoPlan.LiveSentence(span: .init(start: 0, end: 1_000), text: "  "),
    ]

    #expect(StageTwoPlan.liveSentences(finals: spans, lives: lives) == [0: "あ"])
}

// MARK: - 1対多（ライブの1文が複数の確定版にまたがる）の切り出し

private func run(_ text: String, _ start: Int64, _ end: Int64) -> TranscriptRun {
    TranscriptRun(text: text, startMS: start, endMS: end)
}

private func span(_ start: Int64, _ end: Int64) -> StageTwoPlan.Span {
    StageTwoPlan.Span(start: start, end: end)
}

@Test func aLiveSentenceOverTwoFinalsIsSlicedAtTheFinalsBoundary() {
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 6_000), runs: [run("あい", 0, 2_000), run("うえ", 2_000, 4_000), run("おか", 4_000, 6_000)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 4_000), span(4_000, 6_000)], lives: [live], eligible: [0, 1], matched: [])

    #expect(slices == [0: "あいうえ", 1: "おか"])
}

@Test func aLiveSentenceOverThreeFinalsIsSlicedIntoThree() {
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 9_000), runs: [run("一", 0, 3_000), run("二", 3_000, 6_000), run("三", 6_000, 9_000)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 3_000), span(3_000, 6_000), span(6_000, 9_000)], lives: [live], eligible: [0, 1, 2], matched: [])

    #expect(slices == [0: "一", 1: "二", 2: "三"])
}

@Test func aRunStraddlingABoundaryGoesToTheFinalHoldingMostOfIt() {
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 6_000), runs: [run("前", 0, 3_000), run("またぎ", 3_000, 5_000), run("後", 5_000, 6_000)])

    // 境界が3.5秒なら「またぎ」（3〜5秒）は後の確定版に1.5秒、前に0.5秒
    let mostlyAfter = StageTwoPlan.liveSlices(
        finals: [span(0, 3_500), span(3_500, 6_000)], lives: [live], eligible: [0, 1], matched: [])
    // 境界が4.5秒なら前の確定版に1.5秒、後に0.5秒
    let mostlyBefore = StageTwoPlan.liveSlices(
        finals: [span(0, 4_500), span(4_500, 6_000)], lives: [live], eligible: [0, 1], matched: [])

    #expect(mostlyAfter == [0: "前", 1: "またぎ後"])
    #expect(mostlyBefore == [0: "前またぎ", 1: "後"])
}

@Test func aLiveSentenceWithoutRunsIsNotSliced() {
    let live = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [])

    #expect(
        StageTwoPlan.liveSlices(finals: [span(0, 3_000), span(3_000, 6_000)], lives: [live], eligible: [0, 1], matched: [])
            .isEmpty)
}

@Test func eachRowFallsBackIndependentlyWhenAnotherRowWasFusedOrIsAlreadyMatched() {
    let live = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [run("あ", 0, 3_000), run("い", 3_000, 6_000)])
    let finals = [span(0, 3_000), span(3_000, 6_000)]

    // 後の行が採用された（倒してよくない）時も、前の行は自分の切れ端へ倒す。採用された行へは何も入れない
    #expect(StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [0], matched: []) == [0: "あ"])
    #expect(StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [0, 1], matched: [1]) == [0: "あ"])
    #expect(StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [], matched: []).isEmpty)
}

@Test func aFusedMiddleRowKeepsItsOwnTextWhileTheKeptRowsAroundItFallBack() {
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 9_000), runs: [run("一", 0, 3_000), run("二", 3_000, 6_000), run("三", 6_000, 9_000)])
    let finals = [span(0, 3_000), span(3_000, 6_000), span(6_000, 9_000)]

    let slices = StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [0, 2], matched: [])

    #expect(slices == [0: "一", 2: "三"])
}

@Test func aRowWhoseSliceWouldBeEmptyIsNotFilledButTheOthersAre() {
    let live = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [run("あい", 0, 3_000), run("  ", 3_000, 6_000)])

    #expect(
        StageTwoPlan.liveSlices(finals: [span(0, 3_000), span(3_000, 6_000)], lives: [live], eligible: [0, 1], matched: [])
            == [0: "あい"])
}

@Test func aFinalContestedByTwoLiveSentencesIsNotSlicedButTheUncontestedRowsAre() {
    let first = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [run("あ", 0, 3_000), run("い", 3_000, 6_000)])
    let second = StageTwoPlan.LiveRuns(span: span(3_000, 9_000), runs: [run("う", 3_000, 6_000), run("え", 6_000, 9_000)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 3_000), span(3_000, 6_000), span(6_000, 9_000)], lives: [first, second], eligible: [0, 1, 2],
        matched: [])

    #expect(slices == [0: "あ", 2: "え"])
}

@Test func aLiveSentenceThatFitsOneFinalIsLeftToTheOneToOneRule() {
    let live = StageTwoPlan.LiveRuns(span: span(0, 3_000), runs: [run("あ", 0, 3_000)])

    #expect(StageTwoPlan.liveSlices(finals: [span(0, 3_000)], lives: [live], eligible: [0], matched: []).isEmpty)
}

// MARK: - 隣の確定版の語を、行へ入れない

@Test func aRunInAFinalThatIsNotAnOwnerIsDroppedAndNeverMovedToTheNeighbor() {
    // ライブ0〜10秒。確定版A 0〜4秒・B 4〜8秒・C 8〜14秒。Cの重なりは2秒で、Cの長さ（6秒）の半分に届かずownerではない
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 10_000), runs: [run("あ", 0, 4_000), run("い", 4_000, 8_000), run("Cの語", 8_000, 10_000)])
    let finals = [span(0, 4_000), span(4_000, 8_000), span(8_000, 14_000)]

    let cFused = StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [0, 1], matched: [])
    let cKept = StageTwoPlan.liveSlices(finals: finals, lives: [live], eligible: [0, 1, 2], matched: [])

    #expect(cFused == [0: "あ", 1: "い"])
    #expect(cKept == [0: "あ", 1: "い"])
}

@Test func aOneToOneLiveSentenceOverlappingTheNeighborIsSlicedByItsRuns() {
    // ライブ0〜5秒、確定版A 0〜4秒・B 4〜8秒。BはAの時間に1秒食い込まれる（300msを超える）
    let lives = [
        StageTwoPlan.LiveSentence(
            span: span(0, 5_000), text: "あいうの合成",
            runs: [run("あ", 0, 2_000), run("い", 2_000, 4_000), run("う", 4_000, 5_000)])
    ]

    let sentences = StageTwoPlan.liveSentences(finals: [span(0, 4_000), span(4_000, 8_000)], lives: lives)

    #expect(sentences == [0: "あい"])
}

@Test func aOneToOneLiveSentenceOverlappingTheNeighborWithoutRunsIsNotUsed() {
    let lives = [StageTwoPlan.LiveSentence(span: span(0, 5_000), text: "あいう")]

    #expect(StageTwoPlan.liveSentences(finals: [span(0, 4_000), span(4_000, 8_000)], lives: lives).isEmpty)
}

@Test func aOneToOneLiveSentenceThatOnlyBarelyOverlapsTheNeighborKeepsItsWholeText() {
    let lives = [StageTwoPlan.LiveSentence(span: span(0, 4_200), text: "あいう（合成）")]

    #expect(StageTwoPlan.liveSentences(finals: [span(0, 4_000), span(4_000, 8_000)], lives: lives) == [0: "あいう（合成）"])
}

@Test func aLiveSentenceWhoseRunSpansTheWholeUtteranceIsNotSliced() {
    let live = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [run("あ", 0, 6_000), run("い", 3_000, 6_000)])

    #expect(
        StageTwoPlan.liveSlices(finals: [span(0, 3_000), span(3_000, 6_000)], lives: [live], eligible: [0, 1], matched: [])
            .isEmpty)
}

@Test func recordsGiveTheSlicedNeighborFreeTextForAOneToOneMatchThatOverlapsTheNeighbor() {
    let live = Segment(
        id: UUID(), session: "s", seq: 1, device: "mac1", deviceName: "m", owner: "o", platform: .mac, source: .mic,
        input: .test, start: 0, end: 5_000, text: "あいう",
        runs: [run("あ", 0, 2_000), run("い", 2_000, 4_000), run("う", 4_000, 5_000)])
    let a = segment(text: "確定A", start: 0, end: 4_000, final: 1)
    let b = segment(text: "確定B", start: 4_000, end: 8_000, final: 1)

    let matches = StageTwoPlan.liveMatches(records: records(live: [], finals: [a, b]) + [.segment(live)])

    #expect(matches[a.id]?.text == "あい")
    #expect(matches[b.id] == nil)
}

@Test func aRunInTheGapBetweenTwoFinalsGoesToTheNearestOne() {
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 8_000), runs: [run("あ", 0, 3_000), run("隙", 3_100, 3_900), run("い", 4_000, 8_000)])

    // 確定版は0〜3秒と4〜8秒。隙間の語（3.1〜3.9秒）はどちらからも0.1秒で、同じ距離なら前の確定版
    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 3_000), span(4_000, 8_000)], lives: [live], eligible: [0, 1], matched: [])

    #expect(slices == [0: "あ隙", 1: "い"])
}

// MARK: - 別のライブの文の分を、行から消さない

@Test func aRowAlsoOverlappedByAnotherLiveSentenceIsNotFallenBackButItsNeighborMay() {
    // 確定版A 0〜10秒・B 10〜14秒。ライブk 0〜5秒（Aだけ）、ライブj 6〜14秒（AとBにまたがる）
    let k = StageTwoPlan.LiveRuns(span: span(0, 5_000), runs: [run("kの文", 0, 5_000 - 1)])
    let j = StageTwoPlan.LiveRuns(
        span: span(6_000, 14_000), runs: [run("jのA側", 6_000, 10_000), run("jのB側", 10_000, 14_000)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 10_000), span(10_000, 14_000)], lives: [k, j], eligible: [0, 1], matched: [])

    #expect(slices == [1: "jのB側"])
}

@Test func aSliceCoveringLessThanHalfOfTheRowIsNotUsed() {
    // ライブは0〜10秒。確定版Aは0〜4秒で、runが覆うのは0〜1秒だけ（取りこぼし）
    let live = StageTwoPlan.LiveRuns(
        span: span(0, 10_000), runs: [run("あ", 0, 1_000), run("い", 4_000, 7_000), run("う", 7_000, 10_000)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 4_000), span(4_000, 10_000)], lives: [live], eligible: [0, 1], matched: [])

    #expect(slices == [1: "いう"])
}

@Test func aSingleRunThatCoversTheWholeLiveSentenceIsNotSlicedOrUsedForAOneToOneRow() {
    let whole = StageTwoPlan.LiveRuns(span: span(0, 6_000), runs: [run("全部", 0, 6_000)])
    let oneToOne = [StageTwoPlan.LiveSentence(span: span(0, 5_000), text: "あいう", runs: [run("全部", 0, 5_000)])]

    #expect(
        StageTwoPlan.liveSlices(finals: [span(0, 3_000), span(3_000, 6_000)], lives: [whole], eligible: [0, 1], matched: [])
            .isEmpty)
    #expect(StageTwoPlan.liveSentences(finals: [span(0, 4_000), span(4_000, 8_000)], lives: oneToOne).isEmpty)
}

@Test func aShortLiveSentenceInsideARowStillBlocksTheFallbackOfThatRow() {
    // 確定版A 0〜6秒・B 6〜12秒。長いライブj 1〜12秒がAとBにまたがり、短い200msのライブk（2.0〜2.2秒）がAの中にある
    let j = StageTwoPlan.LiveRuns(span: span(1_000, 12_000), runs: [run("jA側", 1_000, 6_000), run("jB側", 6_000, 12_000)])
    let k = StageTwoPlan.LiveRuns(span: span(2_000, 2_200), runs: [run("k", 2_000, 2_200)])

    let slices = StageTwoPlan.liveSlices(
        finals: [span(0, 6_000), span(6_000, 12_000)], lives: [j, k], eligible: [0, 1], matched: [])

    #expect(slices == [1: "jB側"])
}

@Test func aOneToOneRowThatAnotherLiveSentenceIntrudesIntoIsNotFallenBack() {
    // 確定版A 0〜10秒・B 10〜14秒。ライブk 0〜8秒（Aだけ）、ライブj 8〜14秒（頭の2秒がAの中。重なりは短い方の半分に届かずBだけに属す）
    let lives = [
        StageTwoPlan.LiveSentence(span: span(0, 8_000), text: "kの文"),
        StageTwoPlan.LiveSentence(span: span(8_000, 14_000), text: "jの文"),
    ]

    let sentences = StageTwoPlan.liveSentences(finals: [span(0, 10_000), span(10_000, 14_000)], lives: lives)

    #expect(sentences[0] == nil)
}

@Test func aManyToOneRowThatAnotherLiveSentenceIntrudesIntoIsNotFallenBack() {
    // 確定版A 0〜10秒に、ライブ0〜4秒と4〜8秒が収まる。ライブ8〜14秒の頭の2秒もAの中にある
    let lives = [
        StageTwoPlan.LiveSentence(span: span(0, 4_000), text: "一つ目"),
        StageTwoPlan.LiveSentence(span: span(4_000, 8_000), text: "二つ目"),
        StageTwoPlan.LiveSentence(span: span(8_000, 14_000), text: "隣の文"),
    ]

    #expect(StageTwoPlan.liveSentences(finals: [span(0, 10_000), span(10_000, 14_000)], lives: lives)[0] == nil)
}

@Test func aBlankLiveSentenceInsideARowDoesNotBlockItsFallback() {
    let lives = [
        StageTwoPlan.LiveSentence(span: span(0, 4_000), text: "あいう"),
        StageTwoPlan.LiveSentence(span: span(4_000, 5_000), text: " "),
    ]

    #expect(StageTwoPlan.liveSentences(finals: [span(0, 5_000)], lives: lives) == [0: "あいう"])
}

@Test func aZeroLengthLiveSentenceDoesNotBlockTheFallbackOfAnyRow() {
    let lives = [
        StageTwoPlan.LiveSentence(span: span(0, 4_000), text: "あいう"),
        StageTwoPlan.LiveSentence(span: span(9_000, 9_000), text: "空"),
    ]

    #expect(StageTwoPlan.liveSentences(finals: [span(0, 4_000), span(8_000, 10_000)], lives: lives) == [0: "あいう"])
}
