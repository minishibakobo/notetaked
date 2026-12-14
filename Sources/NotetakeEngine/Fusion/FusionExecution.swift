import Foundation
import NotetakeCore

/// 1件の合成の実行。ライブの`FusionWorker`と、収録後の`StageTwoFusion`が同じ規則（空の候補・timeout・作りすぎ検査）で使う
enum FusionExecution {
    /// 候補が空か1文字だけならmodelを呼ばず`.kept(.skipped)`、modelが投げるかtimeoutすれば`.kept(.failed)`、
    /// 出力が候補に無い内容を足していれば`.kept(.rejected)`
    static func outcome(model: FusionModel, request: FusionRequest, timeout: Duration) async -> FusionOutcome {
        let candidates = [request.primary] + request.secondaries
        // 無音の幻聴（1文字）から用語集の語を作り出した（spike節5）ので、中身が無ければmodelを呼ばない
        guard candidates.contains(where: { hasContent($0.text) }) else { return .kept(reason: .skipped) }
        let reply: FusionReply
        do {
            reply = try await fuse(model, request, timeout: timeout)
        } catch is FusionTimeout {
            return .kept(reason: .failed("timeout"))
        } catch {
            return .kept(reason: .failed("\(error)"))
        }
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard FabricationGuard.accepts(output: text, candidates: candidates, glossary: request.glossary) else {
            return .kept(reason: .rejected)
        }
        return .fused(text: text, basis: reply.basis)
    }

    /// 応答しないmodelの`fuse`は取り消しに応じないことがあるので、structured concurrencyで競わせず、
    /// 先に決着した方を返して残りは放っておく（taskGroupだと取り消しに応じない側を待ってしまう）
    private static func fuse(_ model: FusionModel, _ request: FusionRequest, timeout: Duration) async throws
        -> FusionReply
    {
        let race = FusionRace()
        return try await withCheckedThrowingContinuation { continuation in
            race.start(continuation)
            race.add(
                Task {
                    do {
                        race.resolve(.success(try await model.fuse(request)))
                    } catch {
                        race.resolve(.failure(error))
                    }
                })
            race.add(
                Task {
                    try? await Task.sleep(for: timeout)
                    race.resolve(.failure(FusionTimeout()))
                })
        }
    }

    private static func hasContent(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).count > 1
    }
}

private struct FusionTimeout: Error {}

/// `fuse`とtimeoutの先着1つだけを継続へ返す。決着したら残りのtaskを取り消す
private final class FusionRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<FusionReply, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var resolved = false

    func start(_ continuation: CheckedContinuation<FusionReply, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    func add(_ task: Task<Void, Never>) {
        let cancelNow = lock.withLock {
            if !resolved { tasks.append(task) }
            return resolved
        }
        if cancelNow { task.cancel() }
    }

    func resolve(_ result: Result<FusionReply, Error>) {
        let (continuation, tasks) = lock.withLock {
            guard !resolved else { return (CheckedContinuation<FusionReply, Error>?.none, [Task<Void, Never>]()) }
            resolved = true
            defer { self.continuation = nil; self.tasks = [] }
            return (self.continuation, self.tasks)
        }
        continuation?.resume(with: result)
        for task in tasks { task.cancel() }
    }
}
