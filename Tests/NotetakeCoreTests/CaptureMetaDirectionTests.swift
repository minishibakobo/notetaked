import Foundation
import Testing

@testable import NotetakeCore

@Test func directionLineRoundTripsWithItsSampleRange() throws {
    let line = CaptureMetaLine.direction(
        sample: 16_000, endSample: 32_000, direction: Direction(azimuthDeg: 135.5, confidence: 0.75))

    let encoded = try line.encodedLine()

    #expect(
        encoded == #"{"azimuth_deg":135.5,"confidence":0.75,"end_sample":32000,"sample":16000,"t":"direction"}"#)
    #expect(try CaptureMetaLine.decode(line: encoded) == line)
}

@Test func metaWrittenBeforeDirectionLinesExistedStillDecodes() throws {
    let old = [
        #"{"t":"anchor","sample":0,"ms":1790999999000}"#,
        #"{"t":"device","sample":0,"device":{"name":"iPhone","uid":"u","spatial":true}}"#,
        #"{"t":"state","sample":81920,"ms":1791000004120,"state":"recording"}"#,
    ]

    let lines = try old.map { try CaptureMetaLine.decode(line: $0) }
    let timeline = CaptureTimeline(lines: lines)

    #expect(lines.count == 3)
    #expect(timeline.ms(atSample: 16_000) == Int64(1_791_000_000_000))
    #expect(timeline.directions.isEmpty)
}

@Test func aReaderSkipsDirectionLinesItDoesNotNeedAndKeepsTheOthers() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meta-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("mic.meta.jsonl")
    let text =
        [
            try CaptureMetaLine.anchor(CaptureAnchor(sample: 0, ms: 5)).encodedLine(),
            try CaptureMetaLine.direction(sample: 0, endSample: 16_000, direction: Direction(azimuthDeg: 10, confidence: 1))
                .encodedLine(),
        ].joined(separator: "\n") + "\n"
    try text.write(to: url, atomically: true, encoding: .utf8)

    let lines = try MetaTailReader(url: url).readNew()
    let timeline = CaptureTimeline(lines: lines)

    #expect(lines.count == 2)
    #expect(timeline.ms(atSample: 0) == 5)
    #expect(timeline.directions.map(\.direction.azimuthDeg) == [10])
}

@Test func timelineKeepsDirectionSpansInSampleOrder() {
    let timeline = CaptureTimeline(lines: [
        .direction(sample: 32_000, endSample: 48_000, direction: Direction(azimuthDeg: 90, confidence: 0.5)),
        .direction(sample: 0, endSample: 16_000, direction: Direction(azimuthDeg: 10, confidence: 0.9)),
    ])

    #expect(timeline.directions.map(\.sample) == [0, 32_000])
    #expect(timeline.directions.map(\.endSample) == [16_000, 48_000])
}
