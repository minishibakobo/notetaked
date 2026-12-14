import Foundation
import Testing

@testable import notetaked

/// 停止・区切りの応答（望む状態と`.status`）が、収録を閉じる側の待ちに引きずられないことの土台。
/// 閉じる仕事と、次の収録を始める仕事を直列にしつつ、登録は仕事を待たずに戻る
private final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
}

/// 外から開けるまで進まない門。時間では待たない
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = waiters
        waiters = []
        for continuation in waiting { continuation.resume() }
    }
}

@Test(.timeLimit(.minutes(1))) func enqueueReturnsWithoutWaitingForTheWorkSoTheStatusCanGoOutFirst() async {
    let work = SerialWork()
    let trace = Trace()
    let gate = Gate()

    await work.enqueue {
        await gate.wait()
        trace.add("closed")
    }
    // 停止の応答（望む状態の書き込みと`.status`）は、閉じる仕事がまだ終わっていなくても出せる
    trace.add("desired stopped")
    trace.add("status")
    #expect(trace.all == ["desired stopped", "status"])

    await gate.open()
    await work.waitUntilIdle()
    #expect(trace.all == ["desired stopped", "status", "closed"])
}

@Test(.timeLimit(.minutes(1))) func aLaterWorkWaitsForTheEarlierOneSoANewRecordingBeginsAfterTheOldOneClosed() async {
    let work = SerialWork()
    let trace = Trace()
    let gate = Gate()

    await work.enqueue {
        trace.add("close old: start")
        await gate.wait()
        trace.add("close old: done")
    }
    await work.enqueue { trace.add("begin new") }
    // 新しい収録の`.status`は先に出せる。始める仕事は、閉じ終えるまで動かない
    trace.add("status of new")
    await gate.open()
    await work.waitUntilIdle()

    #expect(trace.all.last == "begin new")
    #expect(trace.all.firstIndex(of: "close old: done")! < trace.all.firstIndex(of: "begin new")!)
    #expect(trace.all.firstIndex(of: "status of new")! < trace.all.firstIndex(of: "close old: done")!)
}

@Test func waitUntilIdleWaitsForEverythingEnqueuedBeforeTheCall() async {
    let work = SerialWork()
    let trace = Trace()
    for index in 0..<5 {
        await work.enqueue { trace.add("\(index)") }
    }
    await work.waitUntilIdle()
    #expect(trace.all == ["0", "1", "2", "3", "4"])
}
