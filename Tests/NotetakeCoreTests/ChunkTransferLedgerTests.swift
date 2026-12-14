import Foundation
import Testing
@testable import NotetakeCore

private func chunkURL(_ index: Int, session: String = "100") -> URL {
    URL(fileURLWithPath: "/chunks/\(session)-\(index).m4a")
}

private func metadata(_ index: Int, session: String = "100") -> WatchChunkMetadata {
    WatchChunkMetadata(
        session: session, index: index, startAtMS: 0, sampleRate: 48_000, device: "w", deviceName: "Watch", owner: "私")
}

private func endMark(_ session: String = "100") -> (url: URL, end: WatchRecordingEnd) {
    let end = WatchRecordingEnd(session: session, lastIndex: 3, device: "w")
    return (URL(fileURLWithPath: "/chunks/\(end.fileName)"), end)
}

@Test func activatedEnqueueSendsAndCountsAsPending() {
    var ledger = ChunkTransferLedger()
    let actions = ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: true)
    #expect(actions == [.sendChunk(fileURL: chunkURL(0), metadata: metadata(0))])
    #expect(ledger.pendingNames == ["100-0.m4a"])
}

@Test func enqueueBeforeActivationDefersUntilFlushed() {
    var ledger = ChunkTransferLedger()
    #expect(ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: false).isEmpty)
    #expect(ledger.pendingNames == ["100-0.m4a"])
    let actions = ledger.flushDeferredAfterActivation(fileExists: { _ in true })
    #expect(actions == [.sendChunk(fileURL: chunkURL(0), metadata: metadata(0))])
    #expect(ledger.flushDeferredAfterActivation(fileExists: { _ in true }).isEmpty)
}

@Test func flushDropsDeferredItemsWhoseFileIsGone() {
    var ledger = ChunkTransferLedger()
    _ = ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: false)
    _ = ledger.enqueueChunk(fileURL: chunkURL(1), metadata: metadata(1), isActivated: false)
    let mark = endMark()
    _ = ledger.enqueueEndMark(fileURL: mark.url, end: mark.end, isActivated: false)
    let actions = ledger.flushDeferredAfterActivation(fileExists: { $0 == chunkURL(1) })
    #expect(actions == [.sendChunk(fileURL: chunkURL(1), metadata: metadata(1))])
}

@Test func flushSendsDeferredEndMarksAfterChunks() {
    var ledger = ChunkTransferLedger()
    let mark = endMark()
    _ = ledger.enqueueEndMark(fileURL: mark.url, end: mark.end, isActivated: false)
    _ = ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: false)
    let actions = ledger.flushDeferredAfterActivation(fileExists: { _ in true })
    #expect(
        actions == [
            .sendChunk(fileURL: chunkURL(0), metadata: metadata(0)),
            .sendEndMark(fileURL: mark.url, end: mark.end),
        ])
}

@Test func successfulFinishCleansUpAndRecordsOnce() {
    var ledger = ChunkTransferLedger()
    _ = ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: true)
    let first = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: nil, atMS: 5)
    #expect(
        first == [
            .cleanupChunk(fileURL: chunkURL(0)),
            .record(WatchObsRecord(atMS: 5, event: .transferFinished, session: "100", index: 0)),
        ])
    #expect(ledger.pendingNames.isEmpty)
    // didFinishと進捗の見張りが両方呼んでも、記録は先に取り除けた1回だけ
    let second = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: nil, atMS: 6)
    #expect(second == [.cleanupChunk(fileURL: chunkURL(0))])
}

@Test func firstFailureReportsRecordsAndAsksForOneResend() {
    var ledger = ChunkTransferLedger()
    _ = ledger.enqueueChunk(fileURL: chunkURL(0), metadata: metadata(0), isActivated: true)
    let actions = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "boom", atMS: 7)
    #expect(
        actions == [
            .reportError("小片の転送に失敗しました: boom"),
            .record(WatchObsRecord(atMS: 7, event: .transferFailed, session: "100", index: 0, detail: "boom")),
            .resendOnce(fileURL: chunkURL(0)),
        ])
    #expect(ledger.pendingNames == ["100-0.m4a"])
}

@Test func secondFailureOfTheSameChunkDoesNotResendAgain() {
    var ledger = ChunkTransferLedger()
    _ = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "a", atMS: 1)
    let actions = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "b", atMS: 2)
    #expect(!actions.contains(.resendOnce(fileURL: chunkURL(0))))
    #expect(actions.count == 2)
}

@Test func successForgetsTheRetryAllowance() {
    var ledger = ChunkTransferLedger()
    _ = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "a", atMS: 1)
    _ = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: nil, atMS: 2)
    let actions = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "c", atMS: 3)
    #expect(actions.contains(.resendOnce(fileURL: chunkURL(0))))
}

@Test func failuresOfDifferentChunksResendIndependently() {
    var ledger = ChunkTransferLedger()
    _ = ledger.chunkFinished(fileURL: chunkURL(0), session: "100", index: 0, failure: "a", atMS: 1)
    let actions = ledger.chunkFinished(fileURL: chunkURL(1), session: "100", index: 1, failure: "a", atMS: 2)
    #expect(actions.contains(.resendOnce(fileURL: chunkURL(1))))
}

@Test func endMarkSuccessRemovesTheFileAndFailureKeepsIt() {
    var ledger = ChunkTransferLedger()
    let mark = endMark()
    #expect(ledger.endMarkFinished(fileURL: mark.url, failure: nil) == [.removeFile(fileURL: mark.url)])
    #expect(
        ledger.endMarkFinished(fileURL: mark.url, failure: "x") == [.reportError("終わりの印の転送に失敗しました: x")])
}

@Test func endMarkScanSkipsInFlightAndNonEndmarkFiles() {
    var ledger = ChunkTransferLedger()
    let queued = endMark("200")
    _ = ledger.enqueueEndMark(fileURL: queued.url, end: queued.end, isActivated: false)
    let names = ["100.endmark", "200.endmark", "300.endmark", "100-0.m4a", "100-0.m4a.json"]
    let actions = ledger.endMarksToRecover(directoryFileNames: names, outstandingEndNames: ["300.endmark"])
    #expect(actions == [.recoverEndMark(fileName: "100.endmark")])
}

@Test func endMarkFinishedMakesItRecoverableAgain() {
    var ledger = ChunkTransferLedger()
    let mark = endMark()
    _ = ledger.enqueueEndMark(fileURL: mark.url, end: mark.end, isActivated: true)
    #expect(ledger.endMarksToRecover(directoryFileNames: ["100.endmark"], outstandingEndNames: []).isEmpty)
    _ = ledger.endMarkFinished(fileURL: mark.url, failure: "x")
    #expect(
        ledger.endMarksToRecover(directoryFileNames: ["100.endmark"], outstandingEndNames: [])
            == [.recoverEndMark(fileName: "100.endmark")])
}

@Test func flushedEndMarkIsInFlightForTheScan() {
    var ledger = ChunkTransferLedger()
    let mark = endMark()
    _ = ledger.enqueueEndMark(fileURL: mark.url, end: mark.end, isActivated: false)
    _ = ledger.flushDeferredAfterActivation(fileExists: { _ in true })
    #expect(ledger.endMarksToRecover(directoryFileNames: ["100.endmark"], outstandingEndNames: []).isEmpty)
}

@Test func adoptingOutstandingNamesCountsThemAsPendingUntilPruned() {
    var ledger = ChunkTransferLedger()
    ledger.adoptOutstanding(names: ["100-0.m4a", "100-1.m4a"])
    #expect(ledger.pendingNames == ["100-0.m4a", "100-1.m4a"])
    ledger.retainPending(where: { $0 == "100-1.m4a" })
    #expect(ledger.pendingNames == ["100-1.m4a"])
}

@Test func resultRecordTellsSuccessFromFailure() {
    #expect(ChunkTransferLedger.resultRecord(session: nil, index: nil, failure: nil, atMS: 1).event == .transferFinished)
    let failed = ChunkTransferLedger.resultRecord(session: "s", index: 2, failure: "e", atMS: 1)
    #expect(failed.event == .transferFailed)
    #expect(failed.detail == "e")
}
