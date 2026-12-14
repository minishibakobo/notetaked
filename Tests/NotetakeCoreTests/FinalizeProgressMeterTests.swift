import XCTest

@testable import NotetakeCore

final class FinalizeProgressMeterTests: XCTestCase {
    func testTheMeterAveragesEverySourceAndStageAndNeverGoesBack() {
        var meter = FinalizeProgressMeter(sources: [.mic, .system])
        XCTAssertEqual(meter.fraction, 0)
        meter.update(source: .mic, stage: .transcribe, fraction: 1)
        meter.update(source: .mic, stage: .diarize, fraction: 1)
        XCTAssertEqual(meter.fraction, 0.5)
        meter.update(source: .mic, stage: .transcribe, fraction: 0.2)
        XCTAssertEqual(meter.fraction, 0.5, "巻き戻って報告されても表示は戻さない")
        XCTAssertEqual(FinalizeProgressMeter(sources: []).fraction, 1)
    }
}
