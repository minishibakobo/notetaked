import Foundation
import Testing

@testable import NotetakeCore

@Test func aFailureAfterTheFirstStageKeepsTheFinalizedSentencesAndSaysSo() {
    let display = FinalizeOutcomePolicy.failed(prefix: "a", firstStageDone: true, error: "x")
    #expect(display.state == FinalizeStateEvent(prefix: "a", phase: .finalized))
    #expect(display.message?.contains("次の起動で続きから合成します") == true)
}

@Test func aFailureBeforeTheFirstStageIsDoneIsShownAsFailedWithTheReason() {
    let display = FinalizeOutcomePolicy.failed(prefix: "a", firstStageDone: false, error: "reason")
    #expect(display.state == FinalizeStateEvent(prefix: "a", phase: .failed, detail: "reason"))
    #expect(display.message == nil)
}

@Test func anInterruptionIsShownAsWaitingWithAMessage() {
    let display = FinalizeOutcomePolicy.interrupted(prefix: "a")
    #expect(display.state == FinalizeStateEvent(prefix: "a", phase: .waiting))
    #expect(display.message?.contains("中断") == true)
}

@Test func aSkippedJobShowsNothing() {
    #expect(FinalizeOutcomePolicy.skipped() == FinalizeOutcomePolicy.Display(state: nil, message: nil))
}

@Test func afterAManualFailureAFinalizedRecordingKeepsItsRunAndAnUnfinalizedOneGivesUp() {
    #expect(
        FinalizeOutcomePolicy.afterManualFailure(prefix: "a", latestFinalizedRun: 2, error: "x")
            == FinalizeStateEvent(prefix: "a", phase: .finalized, run: 2))
    #expect(
        FinalizeOutcomePolicy.afterManualFailure(prefix: "a", latestFinalizedRun: nil, error: "x")
            == FinalizeStateEvent(prefix: "a", phase: .gaveUp, detail: "x"))
}

@Test func theFirstStageTakesSixTenthsOfTheOverallProgressAndStageTwoTheRest() {
    let recognition = FinalizeUpdate(stage: .recognition, fraction: 0.5, detail: "")
    let fusion = FinalizeUpdate(stage: .fusion, fraction: 0.5, detail: "")
    #expect(abs(FinalizeOverallProgress.fraction(of: recognition, kind: .full) - 0.3) < 1e-9)
    #expect(abs(FinalizeOverallProgress.fraction(of: fusion, kind: .full) - 0.8) < 1e-9)
    #expect(FinalizeOverallProgress.fraction(of: recognition, kind: .fuseOnly) == 0, "二段目だけの仕事は一段目の分を進めない")
    #expect(FinalizeOverallProgress.start(of: .fuseOnly) == 0.6 && FinalizeOverallProgress.start(of: .full) == 0)
}

@Test func theProgressLabelNamesTheStage() {
    #expect(FinalizeOverallProgress.label(of: FinalizeUpdate(stage: .recognition, fraction: 0, detail: "d")) == "一段目 d")
    #expect(FinalizeOverallProgress.label(of: FinalizeUpdate(stage: .fusion, fraction: 0, detail: "d")) == "二段目 d")
}

@Test func givingUpIsShownAsGaveUpWithTheReason() {
    #expect(
        FinalizeOutcomePolicy.gaveUp(prefix: "a", error: "x")
            == FinalizeStateEvent(prefix: "a", phase: .gaveUp, detail: "x"))
}

@Test func waitingForAnAutomaticRetryIsShownAsFailedWithTheReasonAndTheRetryTime() {
    #expect(
        FinalizeOutcomePolicy.retrying(prefix: "a", error: "x", retryAt: 1_000)
            == FinalizeStateEvent(prefix: "a", phase: .failed, detail: "x", retryAt: 1_000))
}
