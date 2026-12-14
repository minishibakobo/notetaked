import Foundation

/// 確定の失敗の数え方と諦め。MacとiPhoneで同じ規則を通す。
/// 回数（`finalize-attempts`）は認識の開始前に+1する。認識の最中にprocessごと落ちる（jetsam・serveの強制終了）と
/// 例外を投げる機会が無く、終わってからの加算では数えられないため、同じ所で落ち続けて諦めに届かない
public enum FinalizeFailurePolicy {
    /// 回数の読み書きの問題。数え方は止めず、呼び出し側が伝える
    public enum Problem: Equatable, Sendable {
        case countUnreadable(String)
        case countUnwritable(String)
    }

    /// 確定の1回の試行。`begin`が開始前の回数を控える
    public struct Attempt: Equatable, Sendable {
        public let sessionDirectory: URL
        /// 開始前の回数
        public let before: Int
        /// 開始前に+1した。取り込みだけの仕事は認識を行わないので数えず、失敗した時だけ数える
        public let counted: Bool
        public let problems: [Problem]
    }

    public enum Verdict: Equatable, Sendable {
        /// 手動の確定し直しの失敗。数えず、自動では繰り返さない
        case manual
        /// 自動の再試行まで待つ間隔（秒。`FinalizeRetryPolicy`）
        case retry(after: TimeInterval)
        /// 自動の再試行を使い切った
        case gaveUp
    }

    public struct Failure: Equatable, Sendable {
        public var verdict: Verdict
        /// 失敗を数えた後の回数。手動は開始前の回数
        public var count: Int
        public var problems: [Problem]
    }

    /// 認識を始める前に呼ぶ。数を読めなければ0として数える
    public static func begin(sessionDirectory: URL, kind: FinalizeJobKind) -> Attempt {
        var problems: [Problem] = []
        var before = 0
        do {
            before = try FinalizeAttempts.read(sessionDirectory: sessionDirectory)
        } catch {
            problems.append(.countUnreadable("\(error)"))
        }
        let counted = kind == .full
        if counted {
            do {
                try FinalizeAttempts.write(before + 1, sessionDirectory: sessionDirectory)
            } catch {
                problems.append(.countUnwritable("\(error)"))
            }
        }
        return Attempt(sessionDirectory: sessionDirectory, before: before, counted: counted, problems: problems)
    }

    /// userが手動の確定し直しを頼んだ。自動の再試行の回数は0へ戻す。
    /// 自動の再試行を使い切った（4以上の）収録は、戻さないと確定し直しの1回の失敗で即`gaveUp`になるため
    public static func manualRequested(sessionDirectory: URL) {
        FinalizeAttempts.clear(sessionDirectory: sessionDirectory)
    }

    /// 取り込みまで成功した。回数を0へ戻す
    public static func succeeded(sessionDirectory: URL) {
        FinalizeAttempts.clear(sessionDirectory: sessionDirectory)
    }

    /// 取り消し（継続の打ち切り・serveの停止）。失敗ではないので、開始前の回数へ戻す
    public static func cancelled(_ attempt: Attempt) {
        restore(attempt)
    }

    /// 手動の失敗は、開始前の回数へ戻して数えない。自動の失敗は数え（開始前に数えていなければここで数える）、
    /// 再試行の間隔か諦めを返す
    public static func failed(_ attempt: Attempt, manual: Bool) -> Failure {
        if manual {
            restore(attempt)
            return Failure(verdict: .manual, count: attempt.before, problems: [])
        }
        let count = attempt.before + 1
        var problems: [Problem] = []
        if !attempt.counted {
            do {
                try FinalizeAttempts.write(count, sessionDirectory: attempt.sessionDirectory)
            } catch {
                problems.append(.countUnwritable("\(error)"))
            }
        }
        let verdict: Verdict =
            FinalizeRetryPolicy.delay(afterFailureCount: count).map { .retry(after: $0) } ?? .gaveUp
        return Failure(verdict: verdict, count: count, problems: problems)
    }

    private static func restore(_ attempt: Attempt) {
        guard attempt.counted else { return }
        try? FinalizeAttempts.write(attempt.before, sessionDirectory: attempt.sessionDirectory)
    }
}
