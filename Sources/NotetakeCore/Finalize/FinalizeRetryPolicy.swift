import Foundation

/// 自動の再試行の間隔と回数
public enum FinalizeRetryPolicy {
    /// 失敗の後、次の自動の再試行までの間隔（秒）。1分後・10分後・60分後
    public static let delays: [TimeInterval] = [60, 600, 3_600]

    /// `failureCount`回失敗した後の、次の再試行までの間隔。再試行を使い切っていればnil
    public static func delay(afterFailureCount failureCount: Int) -> TimeInterval? {
        guard failureCount >= 1, failureCount <= delays.count else { return nil }
        return delays[failureCount - 1]
    }

    /// 最初の確定に続く3回の再試行が全て失敗した
    public static func isGivenUp(failureCount: Int) -> Bool {
        failureCount > delays.count
    }
}
