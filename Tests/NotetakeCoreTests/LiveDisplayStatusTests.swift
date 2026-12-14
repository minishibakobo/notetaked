import Foundation
import Testing
@testable import NotetakeCore

private func status(recording: Bool, prefix: String?) -> StatusEvent {
    StatusEvent(recording: recording, prefix: prefix, sources: [.mic], outputDirectory: "/tmp")
}

private func utterance(_ prefix: String, source: Source = .mic, id: UUID = UUID()) -> Utterance {
    var utterance = Utterance(
        id: id, start: 0, end: 1, speakerID: nil, speaker: "私", text: "文", confidence: nil, source: source,
        platform: .mac, ownerLabel: "私", input: "mic", sources: [id], devices: ["mac"], direction: nil,
        locationInput: "mic", locationPlatform: .mac, locationSource: source, locationDirection: nil,
        locationLevelDBFS: nil)
    utterance.prefix = prefix
    return utterance
}

@Test func theFirstRecordingStatusStartsANewDisplayWithoutAFinishedRecording() {
    var display = LiveDisplay()
    let transition = display.apply(status: status(recording: true, prefix: "p1"), previousPrefix: nil)
    #expect(transition == LiveDisplay.StatusTransition(isNewRecording: true, finishedPrefix: nil, changes: []))
    #expect(display.displayedPrefix == "p1")
}

@Test func aRepeatedStatusOfTheSameRecordingChangesNothing() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(utterance("p1"))
    let transition = display.apply(status: status(recording: true, prefix: "p1"), previousPrefix: "p1")
    #expect(transition == LiveDisplay.StatusTransition(isNewRecording: false, finishedPrefix: nil, changes: []))
    #expect(display.utterances.count == 1)
}

@Test func aRotationFinishesThePreviousRecordingAndClearsTheDisplay() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(utterance("p1"))
    display.setVolatile("暫定", source: .mic)
    let transition = display.apply(status: status(recording: true, prefix: "p2"), previousPrefix: "p1")
    #expect(transition == LiveDisplay.StatusTransition(isNewRecording: true, finishedPrefix: "p1", changes: [.utterances, .volatile]))
    #expect(display.utterances.isEmpty)
    #expect(display.volatile.isEmpty)
    #expect(display.displayedPrefix == "p2")
}

@Test func stoppingKeepsTheUtterancesAndTheDisplayedPrefixButDropsTheVolatileText() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(utterance("p1"))
    display.setVolatile("暫定", source: .system)
    let transition = display.apply(status: status(recording: false, prefix: nil), previousPrefix: "p1")
    #expect(transition == LiveDisplay.StatusTransition(isNewRecording: false, finishedPrefix: "p1", changes: .volatile))
    #expect(display.utterances.count == 1)
    #expect(display.volatile.isEmpty)
    // 停止の後に届く直前の収録の再送は、表示へ反映する
    #expect(display.apply(utterance("p1")).outcome == .added)
    #expect(display.apply(utterance("p0")).outcome == .rejected)
}

@Test func aStatusWhileStoppedWithNoPreviousRecordingFinishesNothing() {
    var display = LiveDisplay()
    let transition = display.apply(status: status(recording: false, prefix: nil), previousPrefix: nil)
    #expect(transition == LiveDisplay.StatusTransition(isNewRecording: false, finishedPrefix: nil, changes: []))
}

@Test func volatileTextIsKeptPerSourceAndAnUtteranceClearsOnlyItsOwnSource() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.setVolatile("マイク", source: .mic)
    display.setVolatile("システム", source: .system)
    #expect(display.apply(utterance("p1", source: .mic)).outcome == .added)
    #expect(display.volatile == [.system: "システム"])
}

@Test func aVolatileTextWithoutAPrefixIsNotFiltered() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.setVolatile("serveのevent", source: .mic)
    #expect(display.volatile[.mic] == "serveのevent")
}

// 何が変わったか（SwiftUIが、暫定文だけの更新で発話一覧を描き直さないための印）

@Test func aVolatileTextChangeReportsOnlyTheVolatileText() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(utterance("p1"))
    #expect(display.setVolatile("暫定", source: .mic) == .volatile)
    #expect(display.setVolatile("暫定の続き", source: .mic) == .volatile)
}

@Test func aVolatileTextEqualToTheShownOneOrFromAnotherRecordingReportsNoChange() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.setVolatile("暫定", source: .mic)
    #expect(display.setVolatile("暫定", source: .mic) == [])
    #expect(display.setVolatile("古い暫定", source: .mic, prefix: "p0") == [])
}

@Test func aNewUtteranceReportsTheVolatileTextTooOnlyWhenItClearedOne() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    #expect(display.apply(utterance("p1")).changes == .utterances)
    display.setVolatile("暫定", source: .mic)
    #expect(display.apply(utterance("p1", source: .system)).changes == .utterances)
    #expect(display.apply(utterance("p1", source: .mic)).changes == [.utterances, .volatile])
}

@Test func aReplacedUtteranceReportsOnlyTheUtterancesAndARejectedOneReportsNothing() {
    let id = UUID()
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.apply(utterance("p1", id: id))
    display.setVolatile("次の暫定", source: .mic)
    #expect(display.apply(utterance("p1", id: id)).changes == .utterances)
    #expect(display.apply(utterance("p0")).changes == [])
}

@Test func beginAndClearVolatileReportOnlyWhatWasThere() {
    var display = LiveDisplay()
    #expect(display.begin(prefix: "p1") == [])
    #expect(display.clearVolatile() == [])
    display.apply(utterance("p1"))
    display.setVolatile("暫定", source: .mic)
    #expect(display.clearVolatile() == .volatile)
    #expect(display.begin(prefix: "p2") == .utterances)
}

@Test func aStatusOfTheSameRecordingWhileVolatileTextIsShownChangesNothing() {
    var display = LiveDisplay()
    display.begin(prefix: "p1")
    display.setVolatile("暫定", source: .mic)
    let transition = display.apply(status: status(recording: true, prefix: "p1"), previousPrefix: "p1")
    #expect(transition.changes == [])
}
