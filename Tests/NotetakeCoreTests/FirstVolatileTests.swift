import Foundation
import Testing
@testable import NotetakeCore

@Test func firstVolatileOfARecordingIsRecordedOnceUntilAnUtteranceIsAdded() {
    var marker = FirstVolatileMarker()
    let first = marker.volatileArrived(text: "こん", source: .mic, atMS: 1_000)
    #expect(first == FirstVolatileRecord(atMS: 1_000, source: .mic, chars: 2))
    // 同じ発話の暫定が伸びても、2つ目は記録しない
    #expect(marker.volatileArrived(text: "こんにちは", source: .mic, atMS: 1_200) == nil)

    marker.utteranceAdded(source: .mic)
    let next = marker.volatileArrived(text: "つぎ", source: .mic, atMS: 5_000)
    #expect(next == FirstVolatileRecord(atMS: 5_000, source: .mic, chars: 2))
}

@Test func emptyVolatileIsNotCountedAsFirst() {
    var marker = FirstVolatileMarker()
    #expect(marker.volatileArrived(text: "", source: .mic, atMS: 1_000) == nil)
    #expect(marker.volatileArrived(text: "  \n", source: .mic, atMS: 1_100) == nil)
    // 文字のある暫定が来て初めて「最初」になる
    #expect(marker.volatileArrived(text: "あ", source: .mic, atMS: 1_300)?.atMS == 1_300)
}

@Test func firstVolatileIsTrackedPerSource() {
    var marker = FirstVolatileMarker()
    #expect(marker.volatileArrived(text: "あ", source: .mic, atMS: 1_000) != nil)
    #expect(marker.volatileArrived(text: "い", source: .system, atMS: 1_100) != nil)
    marker.utteranceAdded(source: .mic)
    // micの発話が足されても、systemの待ちは変わらない
    #expect(marker.volatileArrived(text: "いい", source: .system, atMS: 1_200) == nil)
    #expect(marker.volatileArrived(text: "う", source: .mic, atMS: 1_300) != nil)
}

@Test func utteranceAddedBeforeAnyVolatileKeepsWaiting() {
    var marker = FirstVolatileMarker()
    marker.utteranceAdded(source: .mic)
    #expect(marker.volatileArrived(text: "あ", source: .mic, atMS: 1_000) != nil)
}

@Test func firstVolatileLineHasNoBodyAndFixedKeys() throws {
    let line = try FirstVolatileRecord(atMS: 1_766_000_000_123, source: .mic, chars: 3).encodedLine()
    #expect(line == #"{"at":1766000000123,"chars":3,"source":"mic"}"#)
}
