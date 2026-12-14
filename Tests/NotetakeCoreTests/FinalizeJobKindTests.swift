import XCTest

@testable import NotetakeCore

final class FinalizeJobKindTests: XCTestCase {
    func testAnInterruptedJobWhoseFirstStageIsDoneResumesWithOnlyTheSecondStage() {
        for kind in [FinalizeJobKind.full, .importOnly, .fuseOnly] {
            XCTAssertEqual(kind.afterInterruption(firstStageDone: true), .fuseOnly, "\(kind)")
        }
    }

    func testAnInterruptedJobWhoseFirstStageIsNotDoneKeepsItsKind() {
        for kind in [FinalizeJobKind.full, .importOnly, .fuseOnly] {
            XCTAssertEqual(kind.afterInterruption(firstStageDone: false), kind, "\(kind)")
        }
    }

    func testCancellationIsJudgedByTheTypeOrByTheCancelledContext() async {
        struct Other: Error {}
        XCTAssertTrue(CancellationJudge.isCancellation(CancellationError()))
        XCTAssertFalse(CancellationJudge.isCancellation(Other()), "取り消されていない文脈の別のerrorは失敗")
        let inCancelledTask = await Task {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return CancellationJudge.isCancellation(Other())
        }.cancelledValue()
        XCTAssertTrue(inCancelledTask, "取り消された文脈のerrorは、型が違っても取り消し")
    }
}

private extension Task where Failure == Never {
    /// 作ってすぐ取り消し、結果を待つ
    func cancelledValue() async -> Success {
        cancel()
        return await value
    }
}
