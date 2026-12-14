import Foundation

/// 収録が開いていたため確定を見送った仕事の控え。閉じた後に`release`で積み直す
/// （見送った仕事を誰も積み直さないと、次の冷起動まで確定されない）
public struct DeferredJobs<Job: Sendable>: Sendable {
    private var jobs: [String: Job] = [:]

    public init() {}

    public var prefixes: [String] { jobs.keys.sorted() }

    public mutating func hold(_ job: Job, prefix: String) { jobs[prefix] = job }

    /// 新しい仕事が積まれた収録の控えを捨てる（控えより新しい仕事が優先）
    public mutating func discard(prefix: String) { jobs[prefix] = nil }

    /// 開いていない収録の控えを取り出す（順番は収録のprefix順）
    public mutating func release(isOpen: (String) -> Bool) -> [Job] {
        var released: [Job] = []
        for prefix in prefixes where !isOpen(prefix) {
            if let job = jobs.removeValue(forKey: prefix) { released.append(job) }
        }
        return released
    }
}
