import Foundation

/// 収録後の確定の順番待ちの規則。MacとiPhoneで同じ。実行（Task・タイマー・子process）は持たず、呼び出し側が回す。
/// 同じ収録の仕事は、実行中か待ちに1つだけにする
public struct FinalizeJobQueue: Sendable {
    public enum Admission: Equatable, Sendable {
        case accepted
        /// 同じ収録が実行中か待ちにいるため積まなかった
        case duplicate
    }

    public private(set) var pending: [FinalizeJob] = []
    public private(set) var running: FinalizeJob?
    public private(set) var isSuspended = false
    /// 収録が開いていて見送った仕事。閉じた後に`releaseDeferred`で積み直す
    private var deferred = DeferredJobs<FinalizeJob>()

    public init() {}

    public var isEmpty: Bool { pending.isEmpty }

    /// 順番待ちか実行中
    public func isBusy(prefix: String) -> Bool {
        running?.prefix == prefix || pending.contains { $0.prefix == prefix }
    }

    /// 順番待ちにいて、まだ始まっていない手動の確定し直し
    public func isQueuedManual(prefix: String) -> Bool {
        pending.contains { $0.prefix == prefix && $0.manual }
    }

    /// 手動の確定し直しは、その収録の待ちの二段目を捨て、実行中の二段目があってもそれを待たずに積む
    /// （二段目は所要時間に上限が無く、userの確定し直しを待たせないため。実行中の二段目を止めるのは呼び出し側）
    public mutating func enqueue(_ job: FinalizeJob) -> Admission {
        if job.manual {
            pending.removeAll { $0.prefix == job.prefix && $0.kind == .fuseOnly }
        }
        let runningStageTwo = job.manual && running?.kind == .fuseOnly
        let blockedByRunning = running?.prefix == job.prefix && !runningStageTwo
        guard !blockedByRunning, !pending.contains(where: { $0.prefix == job.prefix }) else { return .duplicate }
        pending.append(job)
        return .accepted
    }

    /// 始められる先頭の仕事を取り出して実行中にする。`isReady`が偽の仕事は飛ばす。中断中は取り出さない
    public mutating func startNext(isReady: (FinalizeJob) -> Bool = { _ in true }) -> FinalizeJob? {
        guard !isSuspended, running == nil, let index = pending.firstIndex(where: isReady) else { return nil }
        let job = pending.remove(at: index)
        running = job
        return job
    }

    /// 実行中の仕事を終える。中断は先頭へ戻し、見送りは収録が閉じるまで控える
    public mutating func finish(_ outcome: FinalizeJobOutcome) {
        running = nil
        switch outcome {
        case .completed, .failed: break
        case .interrupted(let resume): pending.insert(resume, at: 0)
        case .skipped(let held): deferred.hold(held, prefix: held.prefix)
        }
    }

    /// まだ始まっていない手動の確定し直しを取り消す
    public mutating func removeQueuedManual(prefix: String) {
        pending.removeAll { $0.prefix == prefix && $0.manual }
    }

    /// 待ちと見送りを全て捨てる（実行中の仕事は止めない）
    public mutating func removeAll() {
        pending = []
        deferred = DeferredJobs()
    }

    /// 前面を離れて継続が打ち切られた間は、新しい仕事を始めない
    public mutating func suspend() { isSuspended = true }

    public mutating func resume() { isSuspended = false }

    // MARK: - 見送り

    public var deferredPrefixes: [String] { deferred.prefixes }

    /// 新しい仕事が積まれた収録の控えを捨てる
    public mutating func discardDeferred(prefix: String) { deferred.discard(prefix: prefix) }

    /// 開いていない収録の控えを取り出す。積み直すのは呼び出し側（`enqueue`）
    public mutating func releaseDeferred(isOpen: (String) -> Bool) -> [FinalizeJob] {
        deferred.release(isOpen: isOpen)
    }
}
