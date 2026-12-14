import Foundation
import NotetakeCore

/// 合成の直列の待ち行列。端末ごとに1本で、待ち行列からmodelへ渡すのは1件ずつ。
/// ただし、timeoutした`fuse`は取り消しに応じないことがあり、その呼び出しは残る。残った呼び出しは待たないので、
/// 次の要求のmodel呼び出しと重なりうる（待つと、応答しないmodel1つで以後の要求が全てtimeoutするため）。
/// `gate`を渡すと、収録後の`StageTwoFusion`とmodelの呼び出しを譲り合う（ライブが優先。重なりの限界は`FusionGate`と同じ）。
/// 未処理が`capacity`を超えたら古いものから諦め（`.kept(.dropped)`）、mic収録の要求をwatchより先に処理する。
/// 文脈は自分が出したoutcomeの文を発話の時系列（primaryの`startMS`の順）に並べた最大5件で、
/// `submit`の`request.context`は上書きする。諦めた要求の文も、その時系列の位置に入る。
/// modelが`timeout`の間に返さなければ`.kept(.failed("timeout"))`にして次へ進む。
/// `finish()`の後（`finish()`の実行中を含む）の`submit`は無視する。
actor FusionWorker {
    private static let contextLimit = 5

    nonisolated let outcomes: AsyncStream<(id: UUID, outcome: FusionOutcome)>
    private let continuation: AsyncStream<(id: UUID, outcome: FusionOutcome)>.Continuation
    private let model: FusionModel?
    private var policy: FusionQueuePolicy
    private var requests: [UUID: FusionRequest] = [:]
    private let timeout: Duration
    private let gate: FusionGate?
    private var history: [(startMS: Int64, sentence: String)] = []
    private var drainTask: Task<Void, Never>?
    private var closed = false

    /// - Parameter model: nilなら（Apple Intelligenceが無効）全ての要求を`.kept(.unavailable)`にする
    /// - Parameter timeout: 1件ごとのmodelの待ち。応答しないmodelで`finish()`が戻らなくならないようにする
    /// - Parameter gate: 他の経路（収録後の二段目）とmodelの呼び出しを直列にする。nilなら譲り合わない。
    ///   使うのは`FusionService`だけで、外からは`FusionService`を通す（このactorはmoduleの外へ出さない）
    init(model: FusionModel?, capacity: Int = 3, timeout: Duration = .seconds(10), gate: FusionGate? = nil) {
        self.model = model
        self.timeout = timeout
        self.gate = gate
        self.policy = FusionQueuePolicy(capacity: capacity)
        (outcomes, continuation) = AsyncStream.makeStream()
    }

    func submit(id: UUID, request: FusionRequest, priority: FusionQueuePolicy.Priority) async {
        guard !closed else { return }
        guard model != nil else {
            emit(id, request: request, .kept(reason: .unavailable))
            return
        }
        // gateへの申告を、待ち行列へ入れる前にする。申告の後に待ち行列が空になっても、二段目が割り込まない
        await gate?.liveDemandAdded()
        guard !closed else {
            await gate?.liveDemandSettled()
            return
        }
        requests[id] = request
        var dropped = 0
        for droppedID in policy.enqueue(id, priority: priority) {
            if let request = requests.removeValue(forKey: droppedID) {
                emit(droppedID, request: request, .kept(reason: .dropped))
                dropped += 1
            }
        }
        if drainTask == nil {
            drainTask = Task { await self.drain() }
        }
        if dropped > 0 { await gate?.liveDemandSettled(dropped) }
    }

    /// まだmodelへ渡していない要求を待ち行列から取り下げる。結果は出さない。
    /// modelへ渡った1件は止めない（応答しないことがある呼び出しを、こちらからは止められないため）
    func withdraw(_ ids: some Sequence<UUID>) async {
        let withdrawn = policy.withdraw(Set(ids))
        for id in withdrawn { requests[id] = nil }
        if !withdrawn.isEmpty { await gate?.liveDemandSettled(withdrawn.count) }
    }

    /// 待ち行列が空になるまで処理して`outcomes`を閉じる
    func finish() async {
        closed = true
        await drainTask?.value
        continuation.finish()
    }

    private func drain() async {
        while let id = policy.next() {
            guard let request = requests.removeValue(forKey: id) else {
                await gate?.liveDemandSettled()
                continue
            }
            emit(id, request: request, await process(request))
            await gate?.liveDemandSettled()
        }
        drainTask = nil
    }

    private func process(_ original: FusionRequest) async -> FusionOutcome {
        guard let model else { return .kept(reason: .unavailable) }
        var request = original
        request.context = history.map(\.sentence)
        let timeout = self.timeout
        guard let gate else { return await FusionExecution.outcome(model: model, request: request, timeout: timeout) }
        let sent = request
        return await gate.runLive { await FusionExecution.outcome(model: model, request: sent, timeout: timeout) }
    }

    private func emit(_ id: UUID, request: FusionRequest, _ outcome: FusionOutcome) {
        let sentence: String
        switch outcome {
        case .fused(let text, _): sentence = text
        case .kept: sentence = request.primary.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !sentence.isEmpty {
            // 同じ開始時刻なら到着順を保つ（後ろへ挿す）
            let index = history.firstIndex { $0.startMS > request.primary.startMS } ?? history.endIndex
            history.insert((request.primary.startMS, sentence), at: index)
            if history.count > Self.contextLimit { history.removeFirst(history.count - Self.contextLimit) }
        }
        continuation.yield((id: id, outcome: outcome))
    }
}
