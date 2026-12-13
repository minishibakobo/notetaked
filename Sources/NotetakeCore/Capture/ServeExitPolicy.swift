import Foundation

/// serveが終わった時（と、孤児の掃除）の判断。Processも`kill`も触らず、結果だけを返す
public enum ServeExitPolicy {
    public struct Verdict: Equatable, Sendable {
        /// 直近の終了理由の表示（"code 1" / "signal 9"）
        public let exitText: String
        /// 予期せぬ終了として利用者へ知らせるか。終了コード0の正常終了は知らせない
        public let reportsError: Bool
    }

    public static func verdict(code: Int32, terminatedBySignal: Bool) -> Verdict {
        Verdict(
            exitText: terminatedBySignal ? "signal \(code)" : "code \(code)",
            reportsError: code != 0 || terminatedBySignal)
    }

    /// serveの生存秒から連続失敗回数を更新する。起動時刻が無ければ生存0秒として数える
    public static func consecutiveFailures(previous: Int, startedAt: Date?, now: Date) -> Int {
        let ranForSeconds = Int(now.timeIntervalSince(startedAt ?? now))
        return ServeRestartPolicy.consecutiveFailures(previous: previous, ranForSeconds: ranForSeconds)
    }

    /// 起動できなかった場合。生存秒が無いので、待ち時間を伸ばすために数え上げるだけ
    public static func consecutiveFailuresAfterLaunchError(previous: Int) -> Int {
        previous + 1
    }

    /// pgrepの出力（1行1pid）から、殺す対象のpidを選ぶ。自分のclientと、このapp自身は除く
    public static func orphanPids(pgrepOutput: String, ownClientPid: Int32?, selfPid: Int32) -> [Int32] {
        pgrepOutput
            .split(separator: "\n")
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 != ownClientPid && $0 != selfPid }
    }
}
