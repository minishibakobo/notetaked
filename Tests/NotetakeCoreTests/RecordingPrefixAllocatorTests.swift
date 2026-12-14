import Foundation
import Testing

@testable import NotetakeCore

private let tokyo = TimeZone(identifier: "Asia/Tokyo")!

private func date(second: Double) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = tokyo
    let base = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 9, minute: 0, second: 0))!
    return base.addingTimeInterval(second)
}

private func prefix(second: Double) -> String {
    SessionStore.prefix(for: date(second: second), timeZone: tokyo)
}

@Test func firstPrefixIsTheCurrentTime() {
    #expect(RecordingPrefixAllocator.next(now: date(second: 0), after: nil, timeZone: tokyo) == "2026-12-14_090000")
}

@Test func laterTimeIsUsedAsIs() {
    let next = RecordingPrefixAllocator.next(now: date(second: 5), after: prefix(second: 0), timeZone: tokyo)
    #expect(next == "2026-12-14_090005")
}

@Test func sameSecondIsShiftedByOneSecond() {
    let next = RecordingPrefixAllocator.next(now: date(second: 0.4), after: prefix(second: 0), timeZone: tokyo)
    #expect(next == "2026-12-14_090001")
}

@Test func startAndTwoRotatesInTheSameSecondGetThreeDistinctPrefixes() {
    let now = date(second: 0)
    var prefixes: [String] = []
    var last: String?
    for _ in 0..<3 {
        let next = RecordingPrefixAllocator.next(now: now, after: last, timeZone: tokyo)
        prefixes.append(next)
        last = next
    }
    #expect(prefixes == ["2026-12-14_090000", "2026-12-14_090001", "2026-12-14_090002"])
}

@Test func neverGoesBackBeforeTheLastPrefixWhenTheClockIsBehind() {
    let next = RecordingPrefixAllocator.next(now: date(second: 0), after: prefix(second: 3), timeZone: tokyo)
    #expect(next == "2026-12-14_090004")
}

@Test func lastPrefixThatIsNotATimestampOnlyAvoidsAnExactMatch() {
    let now = date(second: 0)
    #expect(RecordingPrefixAllocator.next(now: now, after: "2026-12-14_090000-iphone", timeZone: tokyo) == "2026-12-14_090000")
}
