import Foundation
import Testing
@testable import NotetakeCore

private func segment(runs: [TranscriptRun]?) -> Segment {
    Segment(
        id: UUID(), session: "s", seq: 1, device: "mac1", deviceName: "m", owner: "o", platform: .mac, source: .mic,
        input: .test, start: 1_000, end: 3_000, text: "あい", runs: runs)
}

@Test func aSegmentWithRunsRoundTripsThroughJSON() throws {
    let original = segment(
        runs: [TranscriptRun(text: "あ", startMS: 1_000, endMS: 2_000), TranscriptRun(text: "い", startMS: 2_000, endMS: 3_000)])

    let decoded = try NDJSON.decode(try NDJSON.encode(.segment(original)))

    #expect(decoded == .segment(original))
}

@Test func aSegmentWithoutRunsIsWrittenWithoutTheKeyAndRoundTrips() throws {
    let original = segment(runs: nil)

    let line = try NDJSON.encode(.segment(original))

    #expect(!line.contains("\"runs\""))
    #expect(try NDJSON.decode(line) == .segment(original))
}

@Test func aSegmentLineWrittenBeforeRunsExistedStillDecodes() throws {
    let line = """
        {"confidence":null,"clock_offset_ms":0,"device":"mac1","device_name":"m","end":3000,"id":"\(UUID().uuidString)",\
        "input":{"name":"外部マイク","spatial":false,"uid":"external"},"owner":"o","platform":"mac","seq":1,"session":"s",\
        "source":"mic","start":1000,"t":"seg","text":"あい"}
        """

    let record = try NDJSON.decode(line)
    guard case .segment(let decoded) = record else {
        Issue.record("segではない")
        return
    }

    #expect(decoded.runs == nil)
    #expect(decoded.text == "あい")
}

@Test func runsAreWrittenWithShortStableKeys() throws {
    let line = try NDJSON.encode(
        .segment(segment(runs: [TranscriptRun(text: "あ", startMS: 1_000, endMS: 2_000)])))

    #expect(line.contains(#""runs":[{"end":2000,"start":1000,"text":"あ"}]"#))
}
