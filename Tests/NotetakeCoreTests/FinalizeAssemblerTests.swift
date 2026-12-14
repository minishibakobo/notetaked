import Foundation
import Testing
@testable import NotetakeCore

private let usb = InputDevice(name: "外部マイク", uid: "external", spatial: false)

/// sample 0が1_000_000ms、10秒の音声の後に10秒の途切れ（sample 160_000が1_020_000ms）
private func timeline() -> CaptureTimeline {
    CaptureTimeline(lines: [
        .anchor(CaptureAnchor(sample: 0, ms: 1_000_000)),
        .device(sample: 0, device: .test),
        .anchor(CaptureAnchor(sample: 160_000, ms: 1_020_000)),
        .device(sample: 160_000, device: usb),
    ])
}

private func phrase(_ text: String, _ start: Int64, _ end: Int64) -> TranscribedPhrase {
    TranscribedPhrase(runs: [TranscriptRun(text: text, startMS: start, endMS: end)], confidence: 0.8)
}

@Test func assemblerConvertsTimesAcrossAGapAndFollowsTheDevice() throws {
    let result = try FinalizeAssembler.sourceResult(
        source: .mic,
        phrases: [phrase("途切れの前", 2_000, 3_000), phrase("途切れの後", 11_000, 12_500)],
        turns: [
            SpeakerTurn(speaker: "S1", startMS: 0, endMS: 10_000),
            SpeakerTurn(speaker: "S2", startMS: 10_000, endMS: 14_000),
        ],
        centroids: ["S1": [1, 0], "S2": [0, 1]],
        timeline: timeline(), levelDBFS: { Double($0.count) }, fallbackInput: usb)

    #expect(result.utterances.map(\.start) == [1_002_000, 1_021_000])
    #expect(result.utterances.map(\.end) == [1_003_000, 1_022_500])
    #expect(result.utterances.map(\.input) == [.test, usb])
    #expect(result.utterances.map(\.speaker) == ["S1", "S2"])
    #expect(result.utterances[0].levelDBFS == 16_000)
    #expect(result.utterances[0].confidence == 0.8)
    #expect(result.speakers.map(\.local) == ["S1", "S2"])
    #expect(result.speakers.map(\.seconds) == [10, 4])
    #expect(result.speakers.map(\.centroid) == [[1, 0], [0, 1]])
    #expect(result.speakers[1].firstStartMS == 1_021_000)
    #expect(result.speakers[0].excerpt == "途切れの前")
}

@Test func systemUsesTheSystemInputAndDeviceLessMicUsesTheFallback() throws {
    let phrases = [phrase("発話", 1_000, 2_000)]
    let anchorOnly = CaptureTimeline(lines: [.anchor(CaptureAnchor(sample: 0, ms: 5_000))])
    let system = try FinalizeAssembler.sourceResult(
        source: .system, phrases: phrases, turns: [], centroids: [:], timeline: timeline(),
        levelDBFS: { _ in -30 }, fallbackInput: usb)
    #expect(system.utterances.map(\.input) == [.system])
    #expect(system.utterances.map(\.speaker) == [nil])
    #expect(system.speakers.isEmpty)

    let mic = try FinalizeAssembler.sourceResult(
        source: .mic, phrases: phrases, turns: [], centroids: [:], timeline: anchorOnly,
        levelDBFS: { _ in -30 }, fallbackInput: usb)
    #expect(mic.utterances.map(\.input) == [usb])
}

@Test func assemblerFailsWithoutAnAnchor() {
    #expect(throws: FinalizeAssemblyError.noAnchor(.mic)) {
        _ = try FinalizeAssembler.sourceResult(
            source: .mic, phrases: [phrase("発話", 0, 1_000)], turns: [], centroids: [:],
            timeline: CaptureTimeline(), levelDBFS: { _ in 0 }, fallbackInput: usb)
    }
}

@Test func assemblerTruncatesTheExcerpt() throws {
    let long = String(repeating: "あ", count: 100)
    let result = try FinalizeAssembler.sourceResult(
        source: .mic, phrases: [phrase(long, 0, 1_000)], turns: [SpeakerTurn(speaker: "S1", startMS: 0, endMS: 1_000)],
        centroids: [:], timeline: timeline(), levelDBFS: { _ in 0 }, fallbackInput: usb)
    #expect(result.speakers[0].excerpt.count == FinalizeAssembler.excerptLength)
    #expect(result.speakers[0].centroid.isEmpty)
}

@Test func finalizeResultRoundTrips() throws {
    let utterance = FinalizeUtterance(
        id: UUID(), speaker: "S1", start: 1, end: 2, text: "発話", confidence: nil, levelDBFS: -20, input: .test)
    let result = FinalizeResult(
        run: 3,
        sources: [
            FinalizeSourceResult(
                source: .mic, utterances: [utterance],
                speakers: [FinalizeSpeaker(local: "S1", seconds: 1.5, excerpt: "発話", firstStartMS: 1, centroid: [0.5])])
        ])
    let data = try JSONEncoder().encode(result)
    #expect(try JSONDecoder().decode(FinalizeResult.self, from: data) == result)
    #expect(String(decoding: data, as: UTF8.self).contains("\"level_dbfs\""))
}

@Test func ownerLabelFollowsTheSource() {
    #expect(OwnerLabel.label(for: .mic, configuredOwner: "山田太郎") == "山田太郎")
    #expect(OwnerLabel.label(for: .system, configuredOwner: "山田太郎") == "リモート")
}

@Test func finalizePathsLiveInTheRawAudioDirectory() {
    let directory = URL(fileURLWithPath: "/tmp/raw/p")
    #expect(CaptureSessionPaths.finalizeResultURL(sessionDirectory: directory).path == "/tmp/raw/p/finalize.json")
    #expect(CaptureSessionPaths.finalizeAttemptsURL(sessionDirectory: directory).path == "/tmp/raw/p/finalize-attempts")
}

// MARK: - 方位

private let east = Direction(azimuthDeg: 90, confidence: 0.8)
private let south = Direction(azimuthDeg: 180, confidence: 0.6)

/// sample 0が1_000_000msの単一のanchor。方位は1秒（16_000 sample）ごとの行
private func directionTimeline(_ spans: [(Int64, Int64, Direction)]) -> CaptureTimeline {
    CaptureTimeline(
        lines: [.anchor(CaptureAnchor(sample: 0, ms: 1_000_000)), .device(sample: 0, device: .test)]
            + spans.map { .direction(sample: $0.0, endSample: $0.1, direction: $0.2) })
}

private func utterances(timeline: CaptureTimeline) throws -> [FinalizeUtterance] {
    try FinalizeAssembler.sourceResult(
        source: .mic, phrases: [phrase("前", 0, 3_000), phrase("後", 3_000, 5_000)], turns: [], centroids: [:],
        timeline: timeline, levelDBFS: { _ in 0 }, fallbackInput: usb
    ).utterances
}

@Test func assemblerGivesEachUtteranceTheDirectionThatOverlapsItLongest() throws {
    // 0〜1秒が東、1〜3秒が南、3〜5秒が東。発話「前」(0〜3秒)は南が2秒で最長、「後」(3〜5秒)は東
    let result = try utterances(
        timeline: directionTimeline([(0, 16_000, east), (16_000, 48_000, south), (48_000, 80_000, east)]))

    #expect(result.map(\.direction) == [south, east])
}

@Test func assemblerLeavesTheDirectionEmptyWithoutDirectionLines() throws {
    let result = try utterances(timeline: directionTimeline([]))

    #expect(result.map(\.direction) == [nil, nil])
}

@Test func assemblerIgnoresDirectionLinesThatDoNotOverlapTheUtterance() throws {
    let result = try utterances(timeline: directionTimeline([(160_000, 176_000, east)]))

    #expect(result.map(\.direction) == [nil, nil])
}

@Test func assemblerPicksTheEarlierDirectionOnATie() throws {
    let result = try FinalizeAssembler.sourceResult(
        source: .mic, phrases: [phrase("発話", 0, 2_000)], turns: [], centroids: [:],
        timeline: directionTimeline([(0, 16_000, east), (16_000, 32_000, south)]), levelDBFS: { _ in 0 },
        fallbackInput: usb
    ).utterances

    #expect(result.map(\.direction) == [east])
}

@Test func utteranceWithoutADirectionEncodesTheSameAsBeforeAndOldFilesStillDecode() throws {
    let plain = FinalizeUtterance(
        id: UUID(), speaker: nil, start: 1, end: 2, text: "発話", confidence: nil, levelDBFS: -20, input: .test)
    let data = try JSONEncoder().encode(plain)
    #expect(!String(decoding: data, as: UTF8.self).contains("direction"))
    #expect(try JSONDecoder().decode(FinalizeUtterance.self, from: data).direction == nil)

    let directed = FinalizeUtterance(
        id: UUID(), speaker: nil, start: 1, end: 2, text: "発話", confidence: nil, levelDBFS: -20, input: .test,
        direction: east)
    #expect(try JSONDecoder().decode(FinalizeUtterance.self, from: JSONEncoder().encode(directed)) == directed)
}
