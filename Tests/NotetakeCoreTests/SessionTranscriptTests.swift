import Foundation
import Testing
@testable import NotetakeCore

@Test func sessionTranscriptRendersFinalSpeakersFromTimedText() throws {
    let plan = FinalizeImport.plan(
        result: FinalizeResult(
            run: 1,
            sources: [
                FinalizeSourceResult(
                    source: .mic,
                    utterances: [
                        FinalizeUtterance(
                            id: UUID(), speaker: "S1", start: 0, end: 1_000, text: "こんにちは", confidence: nil,
                            levelDBFS: -20, input: .test)
                    ],
                    speakers: [FinalizeSpeaker(local: "S1", seconds: 1, excerpt: "こんにちは", firstStartMS: 0, centroid: [1])])
            ]),
        info: CaptureSessionInfo(outputDirectory: "/o", device: "mac1", deviceName: "n", owner: "山田太郎"),
        prefix: "p", previous: nil, receivedAt: 0)
    let text = try plan.records.map { try NDJSON.encode($0) + "\n" }.joined()
    let markdown = SessionTranscript.markdown(timedText: text, timeZone: TimeZone(identifier: "UTC")!)
    #expect(markdown == "00:00:00 **話者1**（Mac）: こんにちは\n")
}

@Test func sessionTranscriptRendersL2TextFromRevision() throws {
    let id = UUID()
    let segment = Segment(
        id: id, session: "s1", seq: 1, device: "mac1", deviceName: "Mac", owner: "山田太郎", platform: .mac,
        source: .mic, input: .test, start: 0, end: 1_000, text: "きょうわはれ")
    let records: [Record] = [
        .segment(segment),
        .revision(RevisionRecord(segment: id, layer: .L2, text: "今日は晴れ", basis: "speech")),
    ]
    let text = try records.map { try NDJSON.encode($0) + "\n" }.joined()
    let markdown = SessionTranscript.markdown(timedText: text, timeZone: TimeZone(identifier: "UTC")!)
    #expect(markdown == "00:00:00 **山田太郎**（Mac）: 今日は晴れ\n")
}

@Test func sessionTranscriptReadsTimedTextWithoutRevisionOrLayer() throws {
    let line = #"{"t":"seg","id":"00000000-0000-0000-0000-000000000001","session":"s","seq":1,"device":"d","device_name":"Mac","owner":"山田太郎","platform":"mac","source":"mic","input":{"name":"x","uid":"u","spatial":false},"start":0,"end":1000,"text":"旧形式","clock_offset_ms":0}"#
    let utterances = SessionTranscript.utterances(timedText: line + "\n")
    #expect(utterances.map(\.text) == ["旧形式"])
    #expect(utterances[0].layer == .L1)
}
