import XCTest

@testable import NotetakeCore

final class RTTMTests: XCTestCase {
    private let rttm = """
        SPEAKER conv 1 0.400 2.000 <NA> <NA> A <NA> <NA>
        SPEAKER conv 1 3.000 1.500 <NA> <NA> B <NA> <NA>
        """

    func testParseReadsSpeakerLinesAsMilliseconds() {
        XCTAssertEqual(
            RTTM.parse(rttm),
            [SpeakerTurn(speaker: "A", startMS: 400, endMS: 2400), SpeakerTurn(speaker: "B", startMS: 3000, endMS: 4500)])
    }

    func testParseSkipsOtherLines() {
        XCTAssertEqual(RTTM.parse("# comment\nSPEAKER x 1 0.0\n\nSPEAKER x 1 1.0 1.0 <NA> <NA> A <NA> <NA>").count, 1)
    }
}
