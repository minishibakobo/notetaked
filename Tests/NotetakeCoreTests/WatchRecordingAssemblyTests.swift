import Foundation
import Testing
@testable import NotetakeCore

private let minute: Int64 = 60_000

@Test func chunksArrivingOutOfOrderAreListedInIndexOrder() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 1_000)
    _ = assembly.accept(index: 2, atMS: 2_000)
    _ = assembly.accept(index: 1, atMS: 3_000)

    #expect(assembly.orderedIndexes == [0, 1, 2])
}

@Test func aDuplicateChunkIsCountedOnce() {
    var assembly = WatchRecordingAssembly()
    let first = assembly.accept(index: 0, atMS: 1_000)
    let second = assembly.accept(index: 1, atMS: 2_000)
    let again = assembly.accept(index: 1, atMS: 9_000)

    #expect(first && second)
    #expect(!again)

    #expect(assembly.orderedIndexes == [0, 1])
    #expect(assembly.lastChunkAtMS == 2_000, "重複は最後の小片の時刻を延ばさない")
}

@Test func theEndMarkArrivingBeforeTheChunksCompletesWhenTheLastIndexArrives() {
    var assembly = WatchRecordingAssembly()
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 2, device: "w"), atMS: 500)
    #expect(assembly.status(nowMS: 600) == .collecting)

    _ = assembly.accept(index: 0, atMS: 1_000)
    _ = assembly.accept(index: 1, atMS: 2_000)
    #expect(assembly.status(nowMS: 3_000) == .collecting)
    #expect(assembly.missingIndexes == [2])

    _ = assembly.accept(index: 2, atMS: 3_000)
    #expect(assembly.status(nowMS: 3_000) == .complete)
    #expect(assembly.missingIndexes.isEmpty)
}

@Test func theEndMarkDoesNotCompleteWhileAMiddleChunkIsMissing() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 1_000)
    _ = assembly.accept(index: 2, atMS: 2_000)
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 2, device: "w"), atMS: 2_500)

    #expect(assembly.status(nowMS: 3_000) == .collecting)
    #expect(assembly.missingIndexes == [1])
}

@Test func withoutAnEndMarkItTimesOutThirtyMinutesAfterTheLastChunk() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 1_000)
    _ = assembly.accept(index: 1, atMS: 2_000)

    #expect(assembly.status(nowMS: 2_000 + 30 * minute - 1) == .collecting)
    #expect(assembly.status(nowMS: 2_000 + 30 * minute) == .timedOut)
    #expect(assembly.orderedIndexes == [0, 1], "時間切れでも、そろっている分は残る")
}

@Test func aMissingChunkWithAnEndMarkAlsoTimesOutFromTheLastChunk() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 1_000)
    _ = assembly.accept(index: 2, atMS: 2_000)
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 2, device: "w"), atMS: 2_500)

    #expect(assembly.status(nowMS: 2_000 + 30 * minute) == .timedOut)
    #expect(assembly.orderedIndexes == [0, 2])
}

@Test func aNewChunkPostponesTheTimeout() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 0)
    _ = assembly.accept(index: 1, atMS: 20 * minute)

    #expect(assembly.status(nowMS: 30 * minute) == .collecting)
    #expect(assembly.status(nowMS: 50 * minute) == .timedOut)
}

@Test func completeWinsOverTimedOut() {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 0, atMS: 0)
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 0, device: "w"), atMS: 10)

    #expect(assembly.status(nowMS: 100 * minute) == .complete)
}

@Test func anEndMarkAloneTimesOutFromItsOwnArrival() {
    var assembly = WatchRecordingAssembly()
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 3, device: "w"), atMS: 5_000)

    #expect(assembly.status(nowMS: 5_000 + 30 * minute - 1) == .collecting)
    #expect(assembly.status(nowMS: 5_000 + 30 * minute) == .timedOut)
    #expect(assembly.orderedIndexes.isEmpty)
}

@Test func anEmptyAssemblyKeepsCollecting() {
    #expect(WatchRecordingAssembly().status(nowMS: 1_000 * minute) == .collecting)
}

@Test func theAssemblySurvivesAJSONRoundTrip() throws {
    var assembly = WatchRecordingAssembly()
    _ = assembly.accept(index: 1, atMS: 10)
    _ = assembly.accept(index: 0, atMS: 20)
    assembly.accept(end: WatchRecordingEnd(session: "100", lastIndex: 1, device: "w"), atMS: 30)

    let decoded = try JSONDecoder().decode(WatchRecordingAssembly.self, from: JSONEncoder().encode(assembly))

    #expect(decoded == assembly)
    #expect(decoded.status(nowMS: 40) == .complete)
}

// MARK: - 終わりの印

@Test func theEndMarkRoundTripsThroughTransferFileMetadata() {
    let end = WatchRecordingEnd(session: "1700000000000", lastIndex: 7, device: "watch-abc")

    #expect(WatchRecordingEnd(metadata: end.metadata) == end)
    #expect(WatchTransferKind.of(end.metadata) == .end)
}

@Test func anEndMarkWithoutTheRequiredKeysIsRejected() {
    #expect(WatchRecordingEnd(metadata: ["kind": "end", "session": "1"]) == nil)
    #expect(WatchRecordingEnd(metadata: ["kind": "end", "session": "1", "last_index": -1, "device": "w"]) == nil)
    #expect(WatchRecordingEnd(metadata: ["session": "1", "last_index": 1, "device": "w"]) == nil, "kindが`end`でなければ小片のmetadata")
}

@Test func transferKindsAreToldApart() {
    #expect(WatchTransferKind.of(["kind": "obs"]) == .obs)
    #expect(WatchTransferKind.of(["kind": "end"]) == .end)
    #expect(WatchTransferKind.of([:]) == .chunk)
    #expect(WatchTransferKind.of(["kind": "unknown"]) == .chunk)
}

// MARK: - prefix

@Test func theWatchPrefixUsesTheSessionStartAndTheWatchMark() {
    let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    // 2026-12-11 15:30:45 JST
    let startMS: Int64 = 1_796_970_645_000
    let prefix = WatchRecordingPrefix.make(startMS: startMS, timeZone: timeZone, taken: { _ in false })

    #expect(prefix == "2026-12-11_153045-watch")
}

@Test func aTakenWatchPrefixMovesToTheNextSecond() {
    let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    let startMS: Int64 = 1_796_970_645_000
    let taken: Set<String> = ["2026-12-11_153045-watch", "2026-12-11_153046-watch"]
    let prefix = WatchRecordingPrefix.make(startMS: startMS, timeZone: timeZone, taken: { taken.contains($0) })

    #expect(prefix == "2026-12-11_153047-watch")
}

@Test func theWatchPrefixNeverCollidesWithTheIPhoneOrMacPrefixOfTheSameSecond() {
    let timeZone = TimeZone(identifier: "Asia/Tokyo")!
    let startMS: Int64 = 1_796_970_645_000
    let watch = WatchRecordingPrefix.make(startMS: startMS, timeZone: timeZone, taken: { _ in false })
    let date = Date(timeIntervalSince1970: Double(startMS) / 1000)

    #expect(watch != SessionStore.prefix(for: date, timeZone: timeZone, mark: "iphone"))
    #expect(watch != SessionStore.prefix(for: date, timeZone: timeZone))
}
