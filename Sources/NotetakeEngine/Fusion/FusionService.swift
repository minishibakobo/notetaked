import Foundation
import NotetakeCore

/// 端末上のLLMへの入口。modelを1つだけ持ち、ライブの合成・収録後の二段目・整形がここを通る。
/// 3つの経路が同じ`FusionGate`で直列になり、ライブが優先される（二段目と整形は`runStageTwo`）。
///
/// ライブの待ち行列（`FusionWorker`）は、端末で1本をactorの寿命で持つ。`FusionWorker`は収録ごとに作って
/// `finish()`で閉じられないので、結果は要求のidで、要求を出した収録へ返す（idはUUIDで収録をまたいで重ならない）。
/// 収録をまたいでも待ち行列を作り直さないので、区切りの後も直前5件の文脈が続く。
/// 優先度（mic収録を先に処理する）と、溢れた時に古いものから諦める規則は`FusionWorker`のもの。
///
/// modelが使えない間（Apple Intelligenceが無効）は、`currentModel()`・`submit`のたびに作り直しを試す。
/// 使えたら以後はそれを使う。待ち行列は、待っている要求が無い時だけ作り直す（作り直すと文脈が消えるため）
public actor FusionService {
    private let makeModel: @Sendable () -> FusionModel?
    private let gate = FusionGate()
    private let capacity: Int
    private let timeout: Duration

    private var model: FusionModel?
    private var worker: FusionWorker
    private var workerHasModel: Bool
    private var consumer: Task<Void, Never>?
    private var handlers: [UUID: @Sendable (FusionOutcome) async -> Void] = [:]

    /// - Parameter model: 合成のmodelを作る。nilなら全ての要求を`.kept(.unavailable)`にする
    public init(model makeModel: @escaping @Sendable () -> FusionModel?, capacity: Int = 3, timeout: Duration = .seconds(10)) {
        self.makeModel = makeModel
        self.capacity = capacity
        self.timeout = timeout
        let model = makeModel()
        self.model = model
        worker = FusionWorker(model: model, capacity: capacity, timeout: timeout, gate: gate)
        workerHasModel = model != nil
    }

    /// 今のmodel。使えない間は呼ぶたびに作り直しを試す
    public func currentModel() async -> FusionModel? {
        await refresh()
        return model
    }

    public func modelAvailable() async -> Bool {
        await currentModel() != nil
    }

    /// ライブの要求を待ち行列へ入れる。結果は`deliver`へ1度だけ届く（`forget`で取り下げた要求は届かない）。
    /// `deliver`は結果の順に1件ずつ呼ばれ、このactorの外で動く
    public func submit(
        id: UUID, request: FusionRequest, priority: FusionQueuePolicy.Priority,
        deliver: @escaping @Sendable (FusionOutcome) async -> Void
    ) async {
        await refresh()
        ensureConsumer()
        handlers[id] = deliver
        await worker.submit(id: id, request: request, priority: priority)
    }

    /// 結果を待たなくなった要求を取り下げる。待ち行列に残っているものはmodelへ渡さず、
    /// 以後その結果が届いても捨てる（閉じた収録の要求が、次の収録の合成を遅らせないため。
    /// modelへ渡った1件は止めない）
    public func forget(_ ids: some Sequence<UUID>) async {
        let ids = Array(ids)
        for id in ids { handlers[id] = nil }
        await worker.withdraw(ids)
    }

    /// 収録後の二段目と整形の1件を、ライブが空いている間に実行する。待つ間に取り消されたら`CancellationError`
    public nonisolated func runStageTwo<T: Sendable>(_ body: @Sendable () async -> T) async throws -> T {
        try await gate.runStageTwo(body)
    }

    /// modelを引き直し、待ち行列がmodelを持たないまま使えるようになっていたら、待っている要求が無い時に作り直す
    private func refresh() async {
        if model == nil { model = makeModel() }
        guard let model, !workerHasModel, handlers.isEmpty else { return }
        let old = worker
        let oldConsumer = consumer
        worker = FusionWorker(model: model, capacity: capacity, timeout: timeout, gate: gate)
        workerHasModel = true
        consumer = nil
        await old.finish()
        await oldConsumer?.value
    }

    /// 結果の受け取りは、`worker`ごとに1つ。作り直した後は新しい`worker`のoutcomesを読む
    private func ensureConsumer() {
        guard consumer == nil else { return }
        let outcomes = worker.outcomes
        consumer = Task { [weak self] in
            for await result in outcomes {
                guard let deliver = await self?.take(result.id) else { continue }
                await deliver(result.outcome)
            }
        }
    }

    private func take(_ id: UUID) -> (@Sendable (FusionOutcome) async -> Void)? {
        handlers.removeValue(forKey: id)
    }
}
