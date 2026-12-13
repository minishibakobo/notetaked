import Foundation

/// serveの見張りの判断。スリープ復帰直後の猶予、再起動の予約が途切れた時の最後の網、ハングの判定
public enum ServeHealthPolicy {
    /// 復帰直後は、serveとcapture-daemonが心拍を書き直す前で古く見えるため、ハングの判定をしない秒数
    public static let wakeGraceSeconds: TimeInterval = 30
    /// 心拍が古いとみなす秒数
    public static let heartbeatStaleSeconds: TimeInterval = 15
    /// 起動〜資産読込〜resumeの正常な待ち時間をハングと誤検知しない、起動直後の猶予秒数
    public static let startupGraceSeconds: TimeInterval = 30

    public static func isInWakeGrace(lastWakeAt: Date?, now: Date) -> Bool {
        guard let lastWakeAt else { return false }
        return now.timeIntervalSince(lastWakeAt) < wakeGraceSeconds
    }

    /// 再起動の予約が途切れてserveが戻らないままになるのを防ぐ最後の網を張るか
    public static func needsSafetyNetRestart(
        daemonRunning: Bool, restartInFlight: Bool, restartScheduled: Bool, hasServeArguments: Bool
    ) -> Bool {
        !daemonRunning && !restartInFlight && !restartScheduled && hasServeArguments
    }

    public static func isServeHung(
        heartbeat: HeartbeatStatus, daemonRunning: Bool, startedAt: Date?, now: Date
    ) -> Bool {
        heartbeat == .stale && daemonRunning
            && now.timeIntervalSince(startedAt ?? .distantPast) >= startupGraceSeconds
    }
}
