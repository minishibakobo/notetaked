import Foundation
import Testing
@testable import NotetakeCore

private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("candidates-\(UUID().uuidString).jsonl")
}

private func candidate(_ text: String, engine: FusionCandidate.Engine = .speech, start: Int64 = 0) -> FusionCandidate {
    FusionCandidate(engine: engine, text: text, startMS: start, endMS: start + 1_000)
}

private func line(_ id: UUID = UUID(), _ text: String, fused: CandidateFusion? = nil) -> CandidatesLine {
    CandidatesLine(
        utterance: id, primary: candidate(text), secondaries: [candidate(text + "D", engine: .dictation)], fused: fused)
}

@Test func writtenLinesReadBackInOrder() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let lines = [line(UUID(), "一"), line(UUID(), "二")]

    try CandidatesFile.write(lines, to: url)

    #expect(try CandidatesFile.read(from: url) == lines)
}

@Test func missingFileReadsAsEmpty() throws {
    #expect(try CandidatesFile.read(from: temporaryURL()).isEmpty)
}

@Test func appendedResultReplacesTheEarlierLineOfTheSameUtteranceKeepingItsPosition() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let first = line(UUID(), "一")
    let second = line(UUID(), "二")
    try CandidatesFile.write([first, second], to: url)

    var fused = first
    fused.fused = CandidateFusion(text: "一（合成）", basis: "mixed")
    try CandidatesFile.append(fused, to: url)

    let read = try CandidatesFile.read(from: url)
    #expect(read.map(\.utterance) == [first.utterance, second.utterance])
    #expect(read[0].fused == CandidateFusion(text: "一（合成）", basis: "mixed"))
    #expect(read[1].fused == nil)
}

@Test func aTornLastLineIsSkippedAndTheNextAppendStartsOnAFreshLine() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    let first = line(UUID(), "一")
    try CandidatesFile.write([first], to: url)
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"utterance":"#.utf8))
    try handle.close()
    #expect(try CandidatesFile.read(from: url) == [first])

    var fused = first
    fused.fused = CandidateFusion(kept: "rejected")
    try CandidatesFile.append(fused, to: url)

    #expect(try CandidatesFile.read(from: url) == [fused])
}

@Test func fusionKeepsTheReasonAndItsDetailAsSeparateKeys() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url) }
    try CandidatesFile.write([line(UUID(), "一", fused: CandidateFusion(kept: "failed", keptDetail: "timeout"))], to: url)

    let raw = try String(contentsOf: url, encoding: .utf8)

    #expect(raw.contains("\"kept\":\"failed\""))
    #expect(raw.contains("\"kept_detail\":\"timeout\""))
    #expect(try CandidatesFile.read(from: url).first?.fused == CandidateFusion(kept: "failed", keptDetail: "timeout"))
}

// MARK: - StageTwoPlan

private func finalSegment(_ id: UUID, run: Int, text: String) -> Record {
    .segment(
        Segment(
            id: id, session: "s", seq: 1, device: "mac1", deviceName: "m", owner: "o", platform: .mac, source: .mic,
            input: .test, start: 0, end: 1_000, text: text, pass: .final, run: run))
}

private let finalized1 = Record.finalized(FinalizedRecord(run: 1, device: "mac1", sources: [.mic]))

@Test func remainingCoversLinesWithoutAResultOrWithoutAnL3Revision() {
    let unfused = UUID(), fusedNotRevised = UUID(), done = UUID()
    let records: [Record] = [
        finalSegment(unfused, run: 1, text: "a"), finalSegment(fusedNotRevised, run: 1, text: "b"),
        finalSegment(done, run: 1, text: "c"), finalized1,
        .revision(RevisionRecord(segment: done, layer: .L3, text: "c")),
    ]
    let fused = CandidateFusion(kept: "skipped")
    let lines = [line(unfused, "a"), line(fusedNotRevised, "b", fused: fused), line(done, "c", fused: fused)]

    #expect(StageTwoPlan.remaining(records: records, lines: lines).map(\.utterance) == [unfused, fusedNotRevised])
}

@Test func remainingIgnoresLinesOfAReplacedRunAndAnL2Revision() {
    let old = UUID(), current = UUID()
    let records: [Record] = [
        finalSegment(old, run: 1, text: "旧"), finalized1, finalSegment(current, run: 2, text: "新"),
        .finalized(FinalizedRecord(run: 2, device: "mac1", sources: [.mic])),
        .revision(RevisionRecord(segment: current, layer: .L2, text: "新")),
    ]

    let remaining = StageTwoPlan.remaining(records: records, lines: [line(old, "旧"), line(current, "新")])

    #expect(remaining.map(\.utterance) == [current])
}

@Test func remainingIsEmptyBeforeTheFinalizedRunIsImported() {
    let id = UUID()
    #expect(StageTwoPlan.remaining(records: [finalSegment(id, run: 1, text: "a")], lines: [line(id, "a")]).isEmpty)
}

@Test func unavailableLinesRemainOnlyWhenAModelCanRetryThem() {
    let id = UUID()
    let records: [Record] = [
        finalSegment(id, run: 1, text: "a"), finalized1,
        .revision(RevisionRecord(segment: id, layer: .L3, text: "a", kept: "unavailable")),
    ]
    let lines = [line(id, "a", fused: CandidateFusion(kept: "unavailable"))]

    #expect(StageTwoPlan.remaining(records: records, lines: lines).isEmpty)
    #expect(StageTwoPlan.remaining(records: records, lines: lines, retryUnavailable: true).map(\.utterance) == [id])
}

@Test func otherKeptReasonsStayFinishedEvenWhenAModelIsAvailable() {
    let ids = ["failed", "rejected", "skipped", "dropped"].map { _ in UUID() }
    var records: [Record] = ids.map { finalSegment($0, run: 1, text: "a") } + [finalized1]
    var lines: [CandidatesLine] = []
    for (id, kept) in zip(ids, ["failed", "rejected", "skipped", "dropped"]) {
        records.append(.revision(RevisionRecord(segment: id, layer: .L3, text: "a", kept: kept)))
        lines.append(line(id, "a", fused: CandidateFusion(kept: kept)))
    }

    #expect(StageTwoPlan.remaining(records: records, lines: lines, retryUnavailable: true).isEmpty)
}

@Test func aRevisionAfterAnUnavailableOneReplacesItInTheFinal() async throws {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("archive-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: output) }
    let id = UUID()
    let prefix = "2026-10-06_100000"
    try TimedFile.append(
        [.session(SessionRecord(id: prefix, started: 0, owner: "o")), finalSegment(id, run: 1, text: "いちばん"), finalized1],
        to: SessionFiles.timedURL(prefix: prefix, directory: output))
    let archive = SessionArchive(timeZone: TimeZone(identifier: "UTC")!)

    try await archive.applyRevisions(
        [RevisionRecord(segment: id, layer: .L3, text: "いちばん", kept: "unavailable")], prefix: prefix, in: output)
    try await archive.applyRevisions(
        [RevisionRecord(segment: id, layer: .L3, text: "1番", basis: "speech")], prefix: prefix, in: output)
    try await archive.applyRevisions(
        [RevisionRecord(segment: id, layer: .L3, text: "別の文", basis: "speech")], prefix: prefix, in: output)

    let final = try String(contentsOf: SessionFiles.finalURL(prefix: prefix, directory: output), encoding: .utf8)
    #expect(final.contains("1番") && !final.contains("別の文"))
}

@Test func aSuccessfulResultWithOnlyAnUnavailableRevisionRemainsEvenWithoutAModel() {
    let id = UUID()
    let records: [Record] = [
        finalSegment(id, run: 1, text: "a"), finalized1,
        .revision(RevisionRecord(segment: id, layer: .L3, text: "a", kept: "unavailable")),
    ]
    let lines = [line(id, "a", fused: CandidateFusion(text: "a。", basis: "speech"))]

    #expect(StageTwoPlan.remaining(records: records, lines: lines).map(\.utterance) == [id])
}

@Test func finalStartsAreTheImportedWallClockTimesOfTheActiveRun() {
    let old = UUID(), current = UUID()
    let records: [Record] = [
        finalSegment(old, run: 1, text: "旧"), finalized1, finalSegment(current, run: 2, text: "新"),
        .finalized(FinalizedRecord(run: 2, device: "mac1", sources: [.mic])),
    ]

    #expect(StageTwoPlan.finalStarts(records: records) == [current: 0])
}

@Test func promoteReplacesTheCandidatesAtomicallyAndDoesNothingWithoutAStagedFile() throws {
    let url = temporaryURL()
    let staging = temporaryURL()
    defer {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: staging)
    }
    let previous = [line(UUID(), "前回")]
    let next = [line(UUID(), "今回")]
    try CandidatesFile.write(previous, to: url)

    #expect(try CandidatesFile.promote(from: staging, to: url) == false)
    #expect(try CandidatesFile.read(from: url) == previous)

    try CandidatesFile.write(next, to: staging)
    #expect(try CandidatesFile.promote(from: staging, to: url) == true)
    #expect(try CandidatesFile.read(from: url) == next)
    #expect(!FileManager.default.fileExists(atPath: staging.path))
}

// MARK: - candidateLines

private func run(_ text: String, _ start: Int64, _ end: Int64) -> TranscriptRun {
    TranscriptRun(text: text, startMS: start, endMS: end)
}

private func utterance(_ id: UUID = UUID(), text: String) -> FinalizeUtterance {
    FinalizeUtterance(
        id: id, speaker: nil, start: 0, end: 0, text: text, confidence: nil, levelDBFS: -20, input: .test)
}

@Test func candidateLinesTieEachUtteranceToItsPhraseCandidates() {
    let phrase = TranscribedPhrase(runs: [run("今日は", 0, 1_000), run("晴れ", 1_000, 2_000)], confidence: 0.9)
    let dictation = candidate("今日は晴れ。", engine: .dictation)
    let id = UUID()

    let lines = FinalizeAssembler.candidateLines(
        transcribed: [(phrase, [candidate("今日は晴れ"), dictation])], turns: [], utterances: [utterance(id, text: "今日は晴れ")])

    #expect(lines.count == 1)
    #expect(lines[0].utterance == id)
    #expect(lines[0].primary.text == "今日は晴れ")
    #expect(lines[0].primary.engine == .speech)
    #expect(lines[0].primary.startMS == 0 && lines[0].primary.endMS == 2_000)
    #expect(lines[0].secondaries == [dictation])
    #expect(lines[0].fused == nil)
}

@Test func aPhraseSplitBySpeakersGetsOnePrimaryPerUtteranceAndNoDictation() {
    let phrase = TranscribedPhrase(runs: [run("はい", 0, 1_000), run("了解です", 1_000, 2_000)], confidence: nil)
    let turns = [SpeakerTurn(speaker: "S1", startMS: 0, endMS: 1_000), SpeakerTurn(speaker: "S2", startMS: 1_000, endMS: 2_000)]
    let ids = [UUID(), UUID()]

    let lines = FinalizeAssembler.candidateLines(
        transcribed: [(phrase, [candidate("はい了解です"), candidate("はい、了解です", engine: .dictation)])],
        turns: turns, utterances: ids.map { utterance($0, text: "") })

    #expect(lines.map(\.utterance) == ids)
    #expect(lines.map(\.primary.text) == ["はい", "了解です"])
    #expect(lines.allSatisfy { $0.secondaries.isEmpty })
}

@Test func candidateLinesStopWhenUtterancesRunOut() {
    let phrase = TranscribedPhrase(runs: [run("一", 0, 1_000)], confidence: nil)

    let lines = FinalizeAssembler.candidateLines(
        transcribed: [(phrase, [candidate("一")]), (phrase, [candidate("一")])], turns: [],
        utterances: [utterance(text: "一")])

    #expect(lines.count == 1)
}

// MARK: - applyRevisions

@Test func applyRevisionsAppendsL3RevisionsOnceAndRewritesTheFinal() async throws {
    let output = FileManager.default.temporaryDirectory.appendingPathComponent("archive-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: output) }
    let id = UUID()
    let prefix = "2026-10-06_100000"
    let timed = SessionFiles.timedURL(prefix: prefix, directory: output)
    try TimedFile.append(
        [
            .session(SessionRecord(id: prefix, started: 0, owner: "o")), finalSegment(id, run: 1, text: "いちばん"),
            finalized1,
        ], to: timed)
    let archive = SessionArchive(timeZone: TimeZone(identifier: "UTC")!)
    let revision = RevisionRecord(segment: id, layer: .L3, text: "1番", basis: "mixed")

    try await archive.applyRevisions([revision], prefix: prefix, in: output)
    try await archive.applyRevisions([revision], prefix: prefix, in: output)

    let records = try await archive.readRecords(prefix: prefix, in: output)
    #expect(records.filter { if case .revision = $0 { true } else { false } }.count == 1)
    let final = try String(contentsOf: SessionFiles.finalURL(prefix: prefix, directory: output), encoding: .utf8)
    #expect(final.contains("1番"))
    #expect(!final.contains("いちばん"))
}
