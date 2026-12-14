import Foundation
import Testing
@testable import NotetakeCore

private func speech(_ text: String, _ start: Int64, _ end: Int64) -> FusionCandidate {
    FusionCandidate(engine: .speech, text: text, startMS: start, endMS: end)
}

private func dictation(_ text: String, _ start: Int64, _ end: Int64) -> FusionCandidate {
    FusionCandidate(engine: .dictation, text: text, startMS: start, endMS: end)
}

@Test func alignerEmitsPrimaryImmediatelyWhenOverlappingFinalArrives() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("今日は晴れです", 0, 3_000), id: id, nowMS: 1_000)
    #expect(aligner.due(nowMS: 1_100).isEmpty)

    aligner.addSecondary(dictation("今日は晴れです", 100, 2_900), nowMS: 2_000)
    let due = aligner.due(nowMS: 2_000)

    #expect(due.map(\.id) == [id])
    #expect(due[0].secondaries.map(\.text) == ["今日は晴れです"])
}

@Test func alignerWaitsPrimaryWaitFromArrivalThenUsesLatestOverlappingVolatile() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("今日は", 0, 3_000), id: id, nowMS: 1_000)
    aligner.updateSecondaryVolatile(dictation("きょうは", 0, 2_800))

    #expect(aligner.due(nowMS: 4_999).isEmpty)
    let due = aligner.due(nowMS: 5_000)

    #expect(due.map(\.id) == [id])
    #expect(due[0].secondaries.map(\.text) == ["きょうは"])
}

@Test func alignerEmitsEmptySecondariesWhenNoFinalNorOverlappingVolatile() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("今日は", 0, 3_000), id: id, nowMS: 0)
    aligner.updateSecondaryVolatile(dictation("別の発話", 5_000, 6_000))

    let due = aligner.due(nowMS: 4_000)

    #expect(due.map(\.id) == [id])
    #expect(due[0].secondaries.isEmpty)
}

@Test func alignerAssignsSecondaryThatArrivedBeforePrimary() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addSecondary(dictation("今日は晴れです", 100, 2_900), nowMS: 1_000)
    aligner.addPrimary(speech("今日は晴れです", 0, 3_000), id: id, nowMS: 2_000)

    let due = aligner.due(nowMS: 2_000)

    #expect(due.map(\.id) == [id])
    #expect(due[0].secondaries.map(\.text) == ["今日は晴れです"])
}

@Test func alignerDropsUnassignedSecondaryAfterOrphanTTL() {
    var aligner = CandidateAligner()
    aligner.addSecondary(dictation("誰にも重ならない", 0, 1_000), nowMS: 0)
    let id = UUID()
    aligner.addPrimary(speech("遅れて来た", 0, 1_000), id: id, nowMS: 10_000)

    let due = aligner.due(nowMS: 14_000)

    #expect(due[0].secondaries.isEmpty)
}

@Test func alignerKeepsUnassignedSecondaryJustBeforeOrphanTTL() {
    var aligner = CandidateAligner()
    aligner.addSecondary(dictation("まだ使える", 0, 1_000), nowMS: 0)
    let id = UUID()
    aligner.addPrimary(speech("遅れて来た", 0, 1_000), id: id, nowMS: 9_999)

    #expect(aligner.due(nowMS: 9_999)[0].secondaries.map(\.text) == ["まだ使える"])
}

@Test func alignerDropsSecondaryArrivingAfterPrimaryWasEmittedWhenNothingElseOverlaps() {
    var aligner = CandidateAligner()
    let first = UUID()
    aligner.addPrimary(speech("一つ目", 0, 1_000), id: first, nowMS: 0)
    #expect(aligner.due(nowMS: 4_000).map(\.id) == [first])

    aligner.addSecondary(dictation("一つ目", 0, 1_000), nowMS: 5_000)
    let second = UUID()
    aligner.addPrimary(speech("次", 20_000, 21_000), id: second, nowMS: 20_000)

    #expect(aligner.due(nowMS: 24_000)[0].secondaries.isEmpty)
}

@Test func alignerAssignsOneSecondaryToEveryOverlappingPrimary() {
    var aligner = CandidateAligner()
    let a = UUID()
    let b = UUID()
    aligner.addPrimary(speech("前半", 0, 2_000), id: a, nowMS: 1_000)
    aligner.addPrimary(speech("後半", 2_000, 4_000), id: b, nowMS: 1_500)
    aligner.addSecondary(dictation("前半後半", 0, 4_000), nowMS: 2_000)

    let due = aligner.due(nowMS: 2_000)

    #expect(due.map(\.id) == [a, b])
    #expect(due.allSatisfy { $0.secondaries.map(\.text) == ["前半後半"] })
}

@Test func alignerTreatsTouchingIntervalsAsNotOverlapping() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("前", 0, 1_000), id: id, nowMS: 0)
    aligner.addSecondary(dictation("後", 1_000, 2_000), nowMS: 500)

    #expect(aligner.due(nowMS: 500).isEmpty)
}

@Test func alignerEmitsEachPrimaryExactlyOnce() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("一度だけ", 0, 3_000), id: id, nowMS: 0)
    aligner.addSecondary(dictation("一度だけ", 0, 3_000), nowMS: 1_000)

    #expect(aligner.due(nowMS: 1_000).map(\.id) == [id])
    #expect(aligner.due(nowMS: 1_001).isEmpty)
    #expect(aligner.due(nowMS: 9_000).isEmpty)
}

@Test func alignerDoesNotAttachSecondaryOverlappingByOneMillisecond() {
    var aligner = CandidateAligner()
    let id = UUID()
    aligner.addPrimary(speech("前の発話", 0, 1_000), id: id, nowMS: 0)
    aligner.addSecondary(dictation("次の発話", 999, 3_000), nowMS: 500)

    #expect(aligner.due(nowMS: 500).isEmpty)
    let due = aligner.due(nowMS: 4_000)
    #expect(due[0].secondaries.isEmpty)
}

@Test func alignerAttachesBoundaryStraddlingSecondaryOnlyToThePrimaryItMostlyOverlaps() {
    var aligner = CandidateAligner()
    let left = UUID()
    let right = UUID()
    aligner.addPrimary(speech("前半", 0, 2_000), id: left, nowMS: 0)
    aligner.addPrimary(speech("後半", 2_000, 4_000), id: right, nowMS: 0)
    aligner.addSecondary(dictation("後半", 1_500, 2_600), nowMS: 1_000)

    let due = aligner.due(nowMS: 1_000)
    #expect(due.map(\.id) == [right])
    #expect(due[0].secondaries.map(\.text) == ["後半"])
    #expect(aligner.due(nowMS: 4_000)[0].secondaries.isEmpty)
}

@Test func alignerAttachesSecondaryStraddlingBoundaryToNeitherWhenBothOverlapsAreBelowHalf() {
    var aligner = CandidateAligner()
    let left = UUID()
    let right = UUID()
    aligner.addPrimary(speech("前", 0, 1_000), id: left, nowMS: 0)
    aligner.addPrimary(speech("後", 1_200, 2_200), id: right, nowMS: 0)
    aligner.addSecondary(dictation("またぐ", 800, 1_400), nowMS: 500)

    #expect(aligner.due(nowMS: 500).isEmpty)
    let due = aligner.due(nowMS: 4_000)
    #expect(due.map(\.id) == [left, right])
    #expect(due.allSatisfy { $0.secondaries.isEmpty })
}

@Test func alignerStopsWaitingForSecondariesOnceTheWaitIsSetToZero() {
    var aligner = CandidateAligner()
    let waiting = UUID()
    let later = UUID()
    aligner.addPrimary(speech("待っている", 0, 1_000), id: waiting, nowMS: 0)
    #expect(aligner.due(nowMS: 100).isEmpty)

    aligner.setPrimaryWait(ms: 0)

    #expect(aligner.due(nowMS: 100).map(\.id) == [waiting])
    aligner.addPrimary(speech("後から来る", 2_000, 3_000), id: later, nowMS: 200)
    #expect(aligner.due(nowMS: 200).map(\.id) == [later])
}

// MARK: - 収録後の一括認識の組（Dの長さの8割以上が収まるSにだけ組にする）

private func pairedSecondaries(
    _ aligner: inout CandidateAligner, primaries: [(String, Int64, Int64)], dictation: FusionCandidate
) -> [String: [String]] {
    var ids: [UUID: String] = [:]
    for (text, start, end) in primaries {
        let id = UUID()
        ids[id] = text
        aligner.addPrimary(speech(text, start, end), id: id, nowMS: 0)
    }
    aligner.addSecondary(dictation, nowMS: 0)
    var result: [String: [String]] = [:]
    for entry in aligner.due(nowMS: Int64.max / 4) { result[ids[entry.id] ?? "?"] = entry.secondaries.map(\.text) }
    return result
}

@Test func batchAlignerPairsADictationInsideOneSpeechPhrase() {
    var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)

    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 0, 5_000), ("後", 5_000, 10_000)], dictation: dictation("D", 500, 4_500))

    #expect(paired == ["前": ["D"], "後": []])
}

@Test func batchAlignerPairsADictationSpanningTwoSpeechPhrasesWithNeitherWhenNoneHoldsEightyPercentOfIt() {
    var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)

    // Dは0〜10秒で、前に4秒（40%）、後に4秒（40%）しか重ならない
    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 1_000, 5_000), ("後", 5_000, 9_000)], dictation: dictation("D", 0, 10_000))

    #expect(paired == ["前": [], "後": []])
}

@Test func batchAlignerPairsADictationMostlyInTheSecondSpeechPhraseOnlyWithThatOne() {
    var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)

    // Dの8割が後の句にある
    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 0, 2_000), ("後", 2_000, 10_000)], dictation: dictation("D", 1_000, 10_000))

    #expect(paired == ["前": [], "後": ["D"]])
}

@Test func batchAlignerKeepsADictationThatOnlyJitterOverlapsTheNextPhrase() {
    var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)

    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 0, 5_000), ("後", 5_000, 10_000)], dictation: dictation("D", 100, 5_300))

    #expect(paired == ["前": ["D"], "後": []])
}

@Test func batchAlignerDoesNotPairASixtyFortySplitDictationWithEitherPhrase() {
    var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)

    // Dは0〜10秒。前の句に6秒（60%）、後の句に4秒（40%）
    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 0, 6_000), ("後", 6_000, 10_000)], dictation: dictation("D", 0, 10_000))

    #expect(paired == ["前": [], "後": []])
}

@Test func batchAlignerPairsADictationAtExactlyEightyPercentButNotBelow() {
    var atBoundary = CandidateAligner(secondaryMustBeMostlyInside: true)
    var below = CandidateAligner(secondaryMustBeMostlyInside: true)

    // Dは0〜10秒。前の句が8秒（ちょうど80%）、79.9%は7,990ms
    let eighty = pairedSecondaries(
        &atBoundary, primaries: [("前", 0, 8_000), ("後", 8_000, 12_000)], dictation: dictation("D", 0, 10_000))
    let justBelow = pairedSecondaries(
        &below, primaries: [("前", 0, 7_990), ("後", 7_990, 12_000)], dictation: dictation("D", 0, 10_000))

    #expect(eighty == ["前": ["D"], "後": []])
    #expect(justBelow == ["前": [], "後": []])
}

@Test func liveAlignerStillPairsADictationWithEveryOverlappingSpeechPhrase() {
    var aligner = CandidateAligner()

    let paired = pairedSecondaries(
        &aligner, primaries: [("前", 1_000, 5_000), ("後", 5_000, 9_000)], dictation: dictation("D", 0, 10_000))

    #expect(paired == ["前": ["D"], "後": ["D"]])
}
