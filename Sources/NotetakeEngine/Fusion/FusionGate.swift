import Foundation

/// 端末上のLLMを使う2つの経路（ライブの`FusionWorker`と、収録後の`StageTwoFusion`）が、
/// 同じmodelの呼び出しを同時に始めないよう、要求の受付を1件ずつ直列にする。
///
/// - ライブを優先する。二段目は、ライブの待ち行列が空（`liveDemand`が0）で、誰も走っていない時だけ1件進む。
///   ライブの要求が二段目の1件の実行中に来たら、その1件が終わるまで待つ（途中で取り消さない）
/// - 通すのは「要求の受付」だけ。timeoutした後もmodelの`fuse`は取り消しに応じずに残ることがあり、
///   gateはそれを待たない。待つと、応答しないmodel1つで以後の要求が全てtimeoutするため。
///   そのため、残った呼び出しと次の要求が重なりうる（重ならないのは、timeoutしなかった呼び出しの間だけ）
actor FusionGate {
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var running = false
    private var liveDemand = 0
    private var liveWaiters: [Waiter] = []
    private var stageTwoWaiters: [Waiter] = []

    init() {}

    /// ライブの待ち行列へ要求が入った。二段目はこれが0に戻るまで進まない
    func liveDemandAdded(_ count: Int = 1) {
        liveDemand += count
    }

    /// ライブの要求が終わった（結果を出した・諦めた）
    func liveDemandSettled(_ count: Int = 1) {
        liveDemand = max(0, liveDemand - count)
        grantNext()
    }

    /// ライブの1件を、他の経路が走っていない間に実行する
    func runLive<T: Sendable>(_ body: @Sendable () async -> T) async -> T {
        // ライブの待ちは取り消さないので、acquireは必ずtrueで戻る
        _ = await acquire(.live, id: UUID())
        defer { release() }
        return await body()
    }

    /// 二段目の1件を、ライブが空いている間に実行する。待っている間に取り消されたら`CancellationError`
    func runStageTwo<T: Sendable>(_ body: @Sendable () async -> T) async throws -> T {
        let id = UUID()
        let granted = await withTaskCancellationHandler {
            await acquire(.stageTwo, id: id)
        } onCancel: {
            Task { await self.abandon(id) }
        }
        guard granted else { throw CancellationError() }
        defer { release() }
        return await body()
    }

    private enum Lane {
        case live
        case stageTwo
    }

    private func acquire(_ lane: Lane, id: UUID) async -> Bool {
        switch lane {
        case .live:
            if !running {
                running = true
                return true
            }
        case .stageTwo:
            if Task.isCancelled { return false }
            if !running, liveWaiters.isEmpty, liveDemand == 0 {
                running = true
                return true
            }
        }
        return await withCheckedContinuation { continuation in
            let waiter = Waiter(id: id, continuation: continuation)
            switch lane {
            case .live: liveWaiters.append(waiter)
            case .stageTwo: stageTwoWaiters.append(waiter)
            }
        }
    }

    private func abandon(_ id: UUID) {
        guard let index = stageTwoWaiters.firstIndex(where: { $0.id == id }) else { return }
        stageTwoWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func release() {
        running = false
        grantNext()
    }

    private func grantNext() {
        guard !running else { return }
        if !liveWaiters.isEmpty {
            running = true
            liveWaiters.removeFirst().continuation.resume(returning: true)
        } else if liveDemand == 0, !stageTwoWaiters.isEmpty {
            running = true
            stageTwoWaiters.removeFirst().continuation.resume(returning: true)
        }
    }
}
