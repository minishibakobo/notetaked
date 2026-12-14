import Foundation
import Testing
@testable import NotetakeCore

@Test func commandExactStrings() throws {
    #expect(try Command.start.encodedLine() == "{\"cmd\":\"start\"}")
    #expect(
        try Command.renameSpeaker(prefix: "2026-10-06_100000", id: "s3", name: "田中").encodedLine()
            == "{\"cmd\":\"rename_speaker\",\"name\":\"田中\",\"prefix\":\"2026-10-06_100000\",\"speaker\":\"s3\"}"
    )
    #expect(
        try Command.mergeSpeakers(prefix: "p", from: "s3", into: "s1").encodedLine()
            == "{\"cmd\":\"merge_speakers\",\"from\":\"s3\",\"into\":\"s1\",\"prefix\":\"p\"}"
    )
    #expect(
        try Command.refinalize(prefix: "p", speakers: 3).encodedLine()
            == "{\"cmd\":\"refinalize\",\"prefix\":\"p\",\"speakers\":3}"
    )
    #expect(
        try Command.refinalize(prefix: "p", speakers: nil).encodedLine()
            == "{\"cmd\":\"refinalize\",\"prefix\":\"p\"}"
    )
    #expect(try Command.rotate.encodedLine() == "{\"cmd\":\"rotate\"}")
}

@Test func commandRoundTrip() throws {
    let commands: [Command] = [
        .start,
        .stop,
        .renameSpeaker(prefix: "p", id: "s3", name: "田中"),
        .mergeSpeakers(prefix: "p", from: "s3", into: "s1"),
        .refinalize(prefix: "p", speakers: nil),
        .refinalize(prefix: "p", speakers: 2),
        .rotate,
        .quit,
    ]
    for command in commands {
        let line = try command.encodedLine()
        #expect(try Command.decode(line: line) == command)
    }
}

@Test func eventRoundTrip() throws {
    let statusEvent = Event.status(
        StatusEvent(recording: true, prefix: "2026-09-12", sources: [.mic, .system], outputDirectory: "/tmp/out")
    )
    let utterance = Utterance(
        id: UUID(),
        start: 1_000,
        end: 2_000,
        speakerID: "g1",
        speaker: "Bash",
        text: "こんにちは",
        confidence: 0.9,
        source: .mic,
        platform: .mac,
        ownerLabel: "bash",
        input: "MacBook Airのマイク",
        sources: [UUID()],
        devices: ["mac-1"],
        direction: nil,
        locationInput: "MacBook Airのマイク",
        locationPlatform: .mac,
        locationSource: .mic,
        locationDirection: nil,
        locationLevelDBFS: nil
    )
    let utteranceEvent = Event.utterance(utterance)
    let volatileEvent = Event.volatile(source: .mic, text: "…")
    let errorEvent = Event.error("something failed")
    let logEvent = Event.log("started recording")
    let inputResetEvent = Event.inputReset

    let events: [Event] = [statusEvent, utteranceEvent, volatileEvent, errorEvent, logEvent, inputResetEvent]
    for event in events {
        let line = try event.encodedLine()
        #expect(try Event.decode(line: line) == event)
    }

    let utteranceLine = try utteranceEvent.encodedLine()
    #expect(utteranceLine.contains("\"speaker_id\""))
    #expect(utteranceLine.contains("\"ev\":\"utterance\""))
}

@Test func retiredPeerMessagesAreUnknown() {
    #expect(throws: ControlError.unknownCommand("pair_code")) {
        try Command.decode(line: #"{"cmd":"pair_code","code":"123456"}"#)
    }
    for ev in ["peer", "peer_seg", "watch_status"] {
        #expect(throws: ControlError.unknownEvent(ev)) {
            try Event.decode(line: "{\"ev\":\"\(ev)\"}")
        }
    }
}

@Test func statusEventNilPrefixOmitsKey() throws {
    let event = Event.status(StatusEvent(recording: false, sources: [], outputDirectory: "/tmp/out"))
    let line = try event.encodedLine()
    #expect(!line.contains("\"prefix\""))
    #expect(try Event.decode(line: line) == event)
}

@Test func statusEventCarriesInputDevice() throws {
    let status = StatusEvent(
        recording: true,
        prefix: "2026-09-13T10-00-00",
        sources: [.mic],
        inputName: "MacBook Airのマイク",
        inputSpatial: false,
        outputDirectory: "/tmp"
    )
    let line = try Event.status(status).encodedLine()
    #expect(line.contains("\"input_name\":\"MacBook Airのマイク\""))
    #expect(line.contains("\"input_spatial\":false"))
}

@Test func statusEventWithoutInputOmitsKeys() throws {
    let status = StatusEvent(recording: false, sources: [], outputDirectory: "/tmp")
    let line = try Event.status(status).encodedLine()
    #expect(!line.contains("input_name"))
}

@Test func inputResetEventExactString() throws {
    #expect(try Event.inputReset.encodedLine() == "{\"ev\":\"input_reset\"}")
}

@Test func unknownEventThrows() {
    #expect(throws: ControlError.unknownEvent("nope")) {
        try Event.decode(line: "{\"ev\":\"nope\"}")
    }
}

@Test func statusEventCarriesCaptureStatesOnlyWhenPresent() throws {
    let recording = StatusEvent(
        recording: true, prefix: "2026-10-03_100000", sources: [.mic, .system], outputDirectory: "/tmp",
        capture: [
            CaptureStatus(source: .mic, state: .recording),
            CaptureStatus(source: .system, state: .retrying, reason: "The stream was stopped by the system"),
        ])
    let line = try Event.status(recording).encodedLine()
    #expect(line.contains("\"capture\":[{"))
    #expect(try Event.decode(line: line) == .status(recording))

    let stopped = try Event.status(StatusEvent(recording: false, sources: [], outputDirectory: "/tmp")).encodedLine()
    #expect(!stopped.contains("capture"))
}

@Test func finalizeEventsRoundTripWithDocumentedKeys() throws {
    let state = Event.finalizeState(
        FinalizeStateEvent(prefix: "p", phase: .failed, run: nil, detail: "進捗が途絶えました", retryAt: 1_791_000_000_000))
    #expect(
        try state.encodedLine()
            == "{\"detail\":\"進捗が途絶えました\",\"ev\":\"finalize_state\",\"phase\":\"failed\",\"prefix\":\"p\",\"retry_at\":1791000000000}"
    )
    let finalized = Event.finalized(
        FinalizedEvent(
            prefix: "p", run: 2,
            speakers: [SpeakerSummary(id: "s1", source: .mic, name: nil, speechSeconds: 12.5, excerpt: "最初の発話")]))
    for event in [state, finalized] {
        #expect(try Event.decode(line: try event.encodedLine()) == event)
    }
}

@Test func eventLineCarriesSendTime() throws {
    let line = try Event.log("x").encodedLine(atMS: 1_791_261_651_127)
    #expect(line == "{\"ev\":\"log\",\"message\":\"x\",\"t\":1791261651127}")
    #expect(try Event.decode(line: line) == .log("x"))
}

@Test func errorEventCarriesAnOptionalKey() throws {
    let keyed = Event.error("failed to append segment: x", key: "archive.live")
    #expect(try Event.decode(line: keyed.encodedLine()) == keyed)
    #expect(try keyed.encodedLine().contains("\"key\":\"archive.live\""))
    #expect(try Event.error("already recording").encodedLine() == "{\"ev\":\"error\",\"message\":\"already recording\"}")
    let legacy = try Event.decode(line: #"{"ev":"error","message":"already recording"}"#)
    #expect(legacy == .error("already recording", key: nil))
}

@Test func resolvedEventRoundTrips() throws {
    let event = Event.resolved(key: "archive.live")
    #expect(try Event.decode(line: event.encodedLine()) == event)
    #expect(try event.encodedLine() == "{\"ev\":\"resolved\",\"key\":\"archive.live\"}")
}

@Test func everyEventKindCarriesSendTime() throws {
    let events: [Event] = [
        .inputReset, .error("e"), .log("l"), .volatile(source: .mic, text: "t"),
        .finalizeState(FinalizeStateEvent(prefix: "p", phase: .waiting)),
    ]
    for event in events {
        #expect(try event.encodedLine(atMS: 5).contains("\"t\":5"))
    }
}

@Test func utteranceEventCarriesLayerAndRevisedMark() throws {
    var utterance = Utterance(
        id: UUID(), start: 0, end: 1_000, speakerID: nil, speaker: "Bash", text: "直した文", confidence: nil,
        source: .mic, platform: .mac, ownerLabel: "bash", input: "マイク", sources: [UUID()], devices: ["mac-1"],
        direction: nil, layer: .L2, l1Text: "なおすまえ",
        locationInput: "マイク", locationPlatform: .mac, locationSource: .mic, locationDirection: nil,
        locationLevelDBFS: nil)
    let event = Event.utterance(utterance)
    let line = try event.encodedLine()
    #expect(line.contains("\"layer\":\"L2\""))
    #expect(try Event.decode(line: line) == event)
    utterance.layer = .L1
    utterance.l1Text = nil
    #expect(try Event.decode(line: try Event.utterance(utterance).encodedLine()) == .utterance(utterance))
}

@Test func utteranceEventWithoutLayerDecodesAsL1() throws {
    let line = try Event.utterance(
        Utterance(
            id: UUID(), start: 0, end: 1, speakerID: nil, speaker: "s", text: "t", confidence: nil, source: .mic,
            platform: .mac, ownerLabel: "o", input: "i", sources: [], devices: [], direction: nil,
            locationInput: "i", locationPlatform: .mac, locationSource: .mic, locationDirection: nil,
            locationLevelDBFS: nil)
    ).encodedLine()
    let legacy = line.replacingOccurrences(of: "\"layer\":\"L1\",", with: "")
    #expect(!legacy.contains("layer"))
    guard case .utterance(let decoded) = try Event.decode(line: legacy) else {
        Issue.record("utteranceではない")
        return
    }
    #expect(decoded.layer == .L1)
    #expect(decoded.l1Text == nil)
}
