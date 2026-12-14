import Foundation
import NotetakeCore

/// 進捗をstderrへ書く。serveがこの行を読んで、メニューの進捗と、進捗が途絶えたかの判断に使う。
/// 割合が上がった時だけ書く
final class FinalizeProgressReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var throttles: [String: FinalizeProgressThrottle] = [:]

    func report(source: Source, stage: FinalizeProgress.Stage, fraction: Double) {
        let key = "\(source.rawValue)-\(stage.rawValue)"
        let percent: Int? = lock.withLock {
            var throttle = throttles[key] ?? FinalizeProgressThrottle()
            let percent = throttle.percent(forFraction: fraction)
            throttles[key] = throttle
            return percent
        }
        guard let percent else { return }
        Self.write(FinalizeProgress(source: source, stage: stage, percent: percent).line)
    }

    static func write(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}
