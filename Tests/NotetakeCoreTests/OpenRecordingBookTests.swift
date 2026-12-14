import XCTest

@testable import NotetakeCore

final class OpenRecordingBookTests: XCTestCase {
    func testStartingTheNextRecordingRightAfterStoppingDoesNotKeepTheStoppedOneOpen() {
        var book = OpenRecordingBook()
        book.opened("old")
        // 停止の後に開始を押した: 新しい収録の準備中（まだ開いていない）は、止めた収録を開いている扱いにしない
        book.closed("old")
        XCTAssertFalse(book.contains("old"))
        XCTAssertFalse(book.contains("new"), "開始の途中（prefixを開く前）はどれも開いていない")

        book.opened("new")
        XCTAssertTrue(book.contains("new"))
        XCTAssertFalse(book.contains("old"), "止めた収録は確定に進める")
    }

    func testARecordingStaysOpenWhileItIsRotatedUntilItIsClosed() {
        var book = OpenRecordingBook()
        book.opened("a")
        book.opened("b")  // 区切り: 新しい収録を開いても、古い収録は閉じ終えるまで開いている
        XCTAssertTrue(book.contains("a") && book.contains("b"))
        book.closed("a")
        XCTAssertFalse(book.contains("a"))
        XCTAssertTrue(book.contains("b"))
    }

    func testADeferredJobIsReleasedOnlyAfterItsRecordingClosed() {
        var book = OpenRecordingBook()
        var deferred = DeferredJobs<String>()
        book.opened("a")
        book.opened("b")
        deferred.hold("job-a", prefix: "a")
        deferred.hold("job-b", prefix: "b")

        XCTAssertEqual(deferred.release(isOpen: { book.contains($0) }), [], "開いている間は積み直さない")

        book.closed("a")
        XCTAssertEqual(deferred.release(isOpen: { book.contains($0) }), ["job-a"], "閉じたら積み直す")
        XCTAssertEqual(deferred.prefixes, ["b"], "積み直した控えは残さない")

        book.closed("b")
        XCTAssertEqual(deferred.release(isOpen: { book.contains($0) }), ["job-b"])
        XCTAssertEqual(deferred.release(isOpen: { _ in false }), [])
    }

    func testAnEnqueuedJobSupersedesTheDeferredOne() {
        var deferred = DeferredJobs<String>()
        deferred.hold("old", prefix: "a")
        deferred.discard(prefix: "a")
        XCTAssertEqual(deferred.release(isOpen: { _ in false }), [])
    }
}
