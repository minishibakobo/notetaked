import Foundation

/// 新しい収録のprefixを決める。同じ秒の中の開始と区切りで、先の収録とprefixが衝突しないようにする
public enum RecordingPrefixAllocator {
    /// `now`の時刻のprefixを返す。ただし直前のprefixの時刻より前には戻さず、同じprefixになる間は1秒ずつずらす。
    /// 直前のprefixとの一致だけを見ると、ずらした時刻から実際の時刻へ戻った時（同じ秒の3回目）に、
    /// 2つ前のprefixを再び使い、先の収録の`timed.jsonl`と生音声ディレクトリへ重なる
    public static func next(now: Date, after lastPrefix: String?, timeZone: TimeZone) -> String {
        var date = now
        if let lastPrefix, let last = SessionStore.date(fromPrefix: lastPrefix, timeZone: timeZone), date <= last {
            date = last
        }
        while SessionStore.prefix(for: date, timeZone: timeZone) == lastPrefix {
            date.addTimeInterval(1)
        }
        return SessionStore.prefix(for: date, timeZone: timeZone)
    }
}
