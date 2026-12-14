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
