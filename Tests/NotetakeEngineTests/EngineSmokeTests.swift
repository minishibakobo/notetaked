import XCTest
@testable import NotetakeEngine

final class EngineSmokeTests: XCTestCase {
    func testVersion() {
        XCTAssertEqual(NotetakeEngine.version, 1)
    }
}
