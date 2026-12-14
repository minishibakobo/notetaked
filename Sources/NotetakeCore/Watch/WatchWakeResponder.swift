import Foundation

/// Watchの合図で背面に起こされたiPhoneが、background taskをいつ取り、いつ終えるかの判定。
/// background taskは1本だけ持つ（背面の残り時間はappで1つなので、2本目を取っても延びない）
public struct WatchWakeResponder: Sendable, Equatable {
    /// 最後の動き（合図・小片の受信・小片の処理）からこの間は終えない。
    /// WCSessionが続けて小片を渡す間を待つ
    public static let settleMS: Int64 = 3_000
    /// `backgroundTimeRemaining`がこれ以下なら、仕事が残っていても終える
    public static let finishMarginSeconds: Double = 5

    public enum WakeAction: Sendable, Equatable {
        case foreground, beginTask, keepTask
    }

    public struct Progress: Sendable, Equatable {
        public var intakeBacklog: Int
        public var remainingSeconds: Double
        public var nowMS: Int64

        public init(intakeBacklog: Int, remainingSeconds: Double, nowMS: Int64) {
            self.intakeBacklog = intakeBacklog
            self.remainingSeconds = remainingSeconds
            self.nowMS = nowMS
        }
    }

    public private(set) var holdsTask = false
    private var lastActivityAtMS: Int64 = 0

    public init() {}

    public mutating func woke(appIsActive: Bool, atMS: Int64) -> WakeAction {
        lastActivityAtMS = atMS
        if appIsActive { return .foreground }
        if holdsTask { return .keepTask }
        holdsTask = true
        return .beginTask
    }

    public mutating func activity(atMS: Int64) {
        lastActivityAtMS = max(lastActivityAtMS, atMS)
    }

    public func shouldEnd(_ progress: Progress) -> Bool {
        guard holdsTask else { return false }
        if progress.remainingSeconds <= Self.finishMarginSeconds { return true }
        if progress.intakeBacklog > 0 { return false }
        if progress.nowMS - lastActivityAtMS < Self.settleMS { return false }
        return true
    }

    /// 終えた時と期限切れの時
    public mutating func taskEnded() {
        holdsTask = false
    }
}
