#if canImport(FoundationModels)
import Foundation
import FoundationModels
import NotetakeCore

/// chunkの整形とtimeoutの先着1つを返す。応答しない整形は取り消しに応じないことがあるので、structured concurrencyで競わせず、
/// 先に決着した方を返して残りは放っておく（taskGroupだと取り消しに応じない側を待ってしまう。`FusionExecution`と同じ考え方）
enum ChunkRace {
    enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        case timedOut

        var value: Value? {
            if case .finished(let value) = self { return value }
            return nil
        }
    }

    /// 呼び出しが取り消された時も、整形の完了を待たず`timedOut`を返す
    static func run<Value: Sendable>(
        timeout: Duration, operation: @escaping @Sendable () async -> Value
    ) async -> Outcome<Value> {
        let race = Race<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.start(continuation)
                race.add(Task { race.resolve(.finished(await operation())) })
                race.add(
                    Task {
                        try? await Task.sleep(for: timeout)
                        race.resolve(.timedOut)
                    })
            }
        } onCancel: {
            race.resolve(.timedOut)
        }
    }

    private final class Race<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Outcome<Value>, Never>?
        private var early: Outcome<Value>?
        private var tasks: [Task<Void, Never>] = []
        private var resolved = false

        func start(_ continuation: CheckedContinuation<Outcome<Value>, Never>) {
            // 継続を渡す前に取り消されていたら、決着済みの結果をそのまま返す
            let ready = lock.withLock { () -> Outcome<Value>? in
                if let early { return early }
                self.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }

        func add(_ task: Task<Void, Never>) {
            let cancelNow = lock.withLock {
                if !resolved { tasks.append(task) }
                return resolved
            }
            if cancelNow { task.cancel() }
        }

        func resolve(_ result: Outcome<Value>) {
            let (continuation, tasks) = lock.withLock { () -> (CheckedContinuation<Outcome<Value>, Never>?, [Task<Void, Never>]) in
                guard !resolved else { return (nil, []) }
                resolved = true
                if continuation == nil { early = result }
                defer { self.continuation = nil; self.tasks = [] }
                return (self.continuation, self.tasks)
            }
            continuation?.resume(returning: result)
            for task in tasks { task.cancel() }
        }
    }
}
#endif
