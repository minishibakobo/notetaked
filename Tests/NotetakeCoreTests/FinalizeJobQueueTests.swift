import Foundation
import Testing

@testable import NotetakeCore

private func job(_ prefix: String, _ kind: FinalizeJobKind = .full, manual: Bool = false) -> FinalizeJob {
    FinalizeJob(prefix: prefix, kind: kind, manual: manual)
}

@Test func theSamePrefixIsNotQueuedTwiceWhilePendingOrRunning() {
    var queue = FinalizeJobQueue()
    #expect(queue.enqueue(job("a")) == .accepted)
    #expect(queue.enqueue(job("a", .importOnly)) == .duplicate)
    #expect(queue.startNext() == job("a"))
    #expect(queue.enqueue(job("a")) == .duplicate, "実行中の収録も積まない")
    #expect(queue.enqueue(job("b")) == .accepted)
    #expect(queue.isBusy(prefix: "a") && queue.isBusy(prefix: "b") && !queue.isBusy(prefix: "c"))
}

@Test func jobsStartInTheOrderTheyWereQueued() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    _ = queue.enqueue(job("b"))
    #expect(queue.startNext()?.prefix == "a")
    #expect(queue.startNext() == nil, "実行中は次を取り出さない")
    queue.finish(.completed)
    #expect(queue.startNext()?.prefix == "b")
}

@Test func aJobThatIsNotReadyIsSkippedInsteadOfBlockingTheOnesBehindIt() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    _ = queue.enqueue(job("b"))
    #expect(queue.startNext(isReady: { $0.prefix == "b" })?.prefix == "b")
    queue.finish(.completed)
    #expect(queue.startNext(isReady: { _ in false }) == nil)
    #expect(queue.isEmpty == false, "取り出せなかった仕事は待ちに残る")
}

@Test func aManualRefinalizeDropsThePendingStageTwoOfTheSameRecording() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a", .fuseOnly))
    _ = queue.enqueue(job("b", .fuseOnly))

    #expect(queue.enqueue(job("a", manual: true)) == .accepted)

    #expect(queue.pending.map(\.prefix) == ["b", "a"])
    #expect(queue.pending.last?.manual == true)
}

@Test func aManualRefinalizeIsQueuedBehindARunningStageTwoButNotBehindARunningFirstStage() {
    var stageTwo = FinalizeJobQueue()
    _ = stageTwo.enqueue(job("a", .fuseOnly))
    _ = stageTwo.startNext()
    #expect(stageTwo.enqueue(job("a", manual: true)) == .accepted, "二段目は待たせない（止めるのは呼び出し側）")

    var firstStage = FinalizeJobQueue()
    _ = firstStage.enqueue(job("a"))
    _ = firstStage.startNext()
    #expect(firstStage.enqueue(job("a", manual: true)) == .duplicate)
}

@Test func aManualRefinalizeDoesNotDropAnotherRecordingsPendingStageTwo() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("b", .fuseOnly))
    _ = queue.enqueue(job("a", manual: true))
    #expect(queue.pending.map(\.prefix) == ["b", "a"])
}

@Test func anInterruptedJobGoesBackToTheFront() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    _ = queue.enqueue(job("b"))
    _ = queue.startNext()

    queue.finish(.interrupted(resume: job("a", .fuseOnly)))

    #expect(queue.startNext() == job("a", .fuseOnly))
}

@Test func aSkippedJobWaitsUntilItsRecordingClosesAndANewJobDiscardsIt() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    _ = queue.enqueue(job("b"))
    _ = queue.startNext()
    queue.finish(.skipped(job("a")))
    _ = queue.startNext()
    queue.finish(.skipped(job("b")))
    #expect(queue.deferredPrefixes == ["a", "b"])

    #expect(queue.releaseDeferred(isOpen: { $0 == "a" }) == [job("b")], "閉じた収録のものだけ戻る")
    queue.discardDeferred(prefix: "a")
    #expect(queue.deferredPrefixes.isEmpty)
}

@Test func aSuspendedQueueStartsNothingUntilResumed() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    queue.suspend()
    #expect(queue.startNext() == nil)
    queue.resume()
    #expect(queue.startNext()?.prefix == "a")
}

@Test func removingAQueuedManualRefinalizeLeavesOtherJobs() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a", manual: true))
    _ = queue.enqueue(job("b"))
    #expect(queue.isQueuedManual(prefix: "a"))
    queue.removeQueuedManual(prefix: "a")
    #expect(queue.pending.map(\.prefix) == ["b"])
    #expect(!queue.isQueuedManual(prefix: "a"))
}

@Test func removeAllDropsPendingAndDeferredButKeepsTheRunningJob() {
    var queue = FinalizeJobQueue()
    _ = queue.enqueue(job("a"))
    _ = queue.enqueue(job("b"))
    _ = queue.startNext()
    queue.finish(.skipped(job("a")))
    _ = queue.startNext()
    _ = queue.enqueue(job("c"))

    queue.removeAll()

    #expect(queue.isEmpty && queue.deferredPrefixes.isEmpty)
    #expect(queue.running?.prefix == "b")
}

@Test func anInterruptedJobWhoseFirstStageIsDoneResumesAsStageTwoWithoutSpeakersOrManual() {
    let manual = FinalizeJob(prefix: "a", kind: .full, speakers: 3, manual: true)

    let resumed = manual.afterInterruption(firstStageDone: true)
    #expect(resumed == FinalizeJob(prefix: "a", kind: .fuseOnly))

    let notDone = manual.afterInterruption(firstStageDone: false)
    #expect(notDone == manual, "一段目が済んでいなければ、人数の指定も手動のまま最初からやり直す")
}
