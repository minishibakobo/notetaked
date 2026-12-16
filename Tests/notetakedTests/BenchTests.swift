import Foundation
import Testing

@testable import notetaked

@Suite struct BenchRowTests {
    @Test func headerHasSixTabSeparatedColumns() {
        #expect(BenchRow.header == "kind\treceived_ms\tstart_ms\tend_ms\tspeaker\ttext")
    }

    @Test func lineHasKindTimesEmptySpeakerAndText() {
        let row = BenchRow(kind: .final, receivedMS: 1500, startMS: 200, endMS: 1300, text: "あい")
        #expect(row.line == "final\t1500\t200\t1300\t\tあい")
    }

    @Test func kindIsWrittenAsItsName() {
        for kind in [BenchKind.final, .volatile, .forced] {
            let row = BenchRow(kind: kind, receivedMS: 0, startMS: 0, endMS: 0, text: "x")
            #expect(row.line.hasPrefix("\(kind.rawValue)\t"))
        }
        #expect(BenchKind.forced.rawValue == "forced")
    }

    @Test func tabsAndNewlinesInTextBecomeSpaces() {
        let row = BenchRow(kind: .volatile, receivedMS: 1, startMS: 2, endMS: 3, text: "a\tb\nc\r\nd")
        #expect(row.line == "volatile\t1\t2\t3\t\ta b c  d")
        #expect(!row.line.dropFirst("volatile\t1\t2\t3\t\t".count).contains(where: { $0 == "\t" || $0.isNewline }))
    }

    @Test func fileTextIsHeaderThenOneLinePerRowEndingWithNewline() {
        let rows = [
            BenchRow(kind: .volatile, receivedMS: 1, startMS: 0, endMS: 1, text: "あ"),
            BenchRow(kind: .final, receivedMS: 2, startMS: 0, endMS: 1, text: "あ"),
        ]
        #expect(BenchRow.fileText(rows) == BenchRow.header + "\nvolatile\t1\t0\t1\t\tあ\nfinal\t2\t0\t1\t\tあ\n")
        #expect(BenchRow.fileText([]) == BenchRow.header + "\n")
    }

    @Test func fastFeedMarkIsTheFirstLineBeforeTheHeader() {
        let rows = [BenchRow(kind: .final, receivedMS: 2, startMS: 0, endMS: 1, text: "あ")]
        #expect(
            BenchRow.fileText(rows, fastFeed: true)
                == "# feed=fast\n" + BenchRow.header + "\nfinal\t2\t0\t1\t\tあ\n")
        #expect(BenchRow.fileText(rows, fastFeed: false) == BenchRow.fileText(rows))
    }
}

@Suite struct BenchStopPolicyTests {
    private let policy = BenchStopPolicy(audioEndMS: 75_000)

    @Test func neverStopsBeforeTheAudioEnds() {
        #expect(!policy.shouldStop(elapsedMS: 74_999, lastResultMS: nil))
        #expect(!policy.shouldStop(elapsedMS: 60_000, lastResultMS: 1_000))
    }

    @Test func stopsThreeSecondsAfterTheLastResult() {
        #expect(!policy.shouldStop(elapsedMS: 80_000, lastResultMS: 78_001))
        #expect(policy.shouldStop(elapsedMS: 81_000, lastResultMS: 78_000))
    }

    @Test func quietIsMeasuredFromTheAudioEndWhenTheLastResultCameBefore() {
        #expect(!policy.shouldStop(elapsedMS: 77_999, lastResultMS: 10_000))
        #expect(policy.shouldStop(elapsedMS: 78_000, lastResultMS: 10_000))
        #expect(!policy.shouldStop(elapsedMS: 77_999, lastResultMS: nil))
        #expect(policy.shouldStop(elapsedMS: 78_000, lastResultMS: nil))
    }

    @Test func stopsTwentySecondsAfterTheAudioEndEvenIfResultsKeepComing() {
        #expect(!policy.shouldStop(elapsedMS: 94_999, lastResultMS: 94_000))
        #expect(policy.shouldStop(elapsedMS: 95_000, lastResultMS: 94_999))
    }
}

@Suite struct BenchEngineNameTests {
    @Test func parsesCommaSeparatedNamesInOrder() throws {
        #expect(try BenchEngineName.parse("s-fast,s-precise,dictation,s-batch") == [.sFast, .sPrecise, .dictation, .sBatch])
        #expect(try BenchEngineName.parse("dictation") == [.dictation])
    }

    @Test func rejectsUnknownEmptyAndDuplicateNames() {
        #expect(throws: (any Error).self) { try BenchEngineName.parse("s-fast,fluid") }
        #expect(throws: (any Error).self) { try BenchEngineName.parse("") }
        #expect(throws: (any Error).self) { try BenchEngineName.parse("s-fast,,dictation") }
        #expect(throws: (any Error).self) { try BenchEngineName.parse("s-fast,s-fast") }
    }

    @Test func rawValueIsTheNameUsedForTheTSVFile() {
        #expect(BenchEngineName.sPrecise.rawValue == "s-precise")
    }
}

@Suite struct BenchSummaryTests {
    private func row(_ kind: BenchKind, _ received: Int, _ text: String = "あい") -> BenchRow {
        BenchRow(kind: kind, receivedMS: received, startMS: 0, endMS: 0, text: text)
    }

    @Test func countsFinalsForcedAndTheirCharacters() {
        let summary = BenchSummary(
            rows: [row(.volatile, 100, "あいう"), row(.final, 200, "あい"), row(.final, 300, "うえお"), row(.forced, 400, "か")],
            audioEndMS: 1000)
        #expect(summary.finalCount == 2)
        #expect(summary.forcedCount == 1)
        #expect(summary.finalChars == 6)
    }

    @Test func longestGapIncludesTheStartAndTheAudioEnd() {
        let summary = BenchSummary(rows: [row(.volatile, 500), row(.final, 900)], audioEndMS: 3000)
        #expect(summary.longestGapMS == 2100)
        let late = BenchSummary(rows: [row(.volatile, 2000)], audioEndMS: 3000)
        #expect(late.longestGapMS == 2000 && late.longestGapMS >= 1000)
    }

    @Test func longestGapUsesTheLastResultWhenItArrivesAfterTheAudioEnd() {
        let summary = BenchSummary(rows: [row(.volatile, 1000), row(.final, 9000)], audioEndMS: 3000)
        #expect(summary.longestGapMS == 8000)
    }

    @Test func noResultsMeansTheWholeAudioIsTheGap() {
        #expect(BenchSummary(rows: [], audioEndMS: 3000).longestGapMS == 3000)
    }

    @Test func forcedRowsAreNotArrivalsForTheGap() {
        let summary = BenchSummary(rows: [row(.volatile, 1000), row(.forced, 20_000)], audioEndMS: 3000)
        #expect(summary.longestGapMS == 2000)
    }

    @Test func lineHasOnlyCountsAndGap() {
        let summary = BenchSummary(rows: [row(.final, 100, "あい")], audioEndMS: 1000)
        #expect(summary.line(engine: "s-fast") == "s-fast\tfinals=1\tforced=0\tfinal_chars=2\tmax_gap_ms=900")
    }
}
