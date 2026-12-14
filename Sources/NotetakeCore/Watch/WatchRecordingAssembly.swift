import Foundation

/// Watchの1回の収録について、届いた小片の番号を集め、収録が終わったか（`complete`）、
/// 終わりの印が来ないまま待ちきれないか（`timedOut`）を判断する。
/// 小片は順不同・重複で届くので、番号の集合だけを持つ。小片の音声の並べ替えは別（`WatchChunkSequencer`）
public struct WatchRecordingAssembly: Codable, Sendable, Equatable {
    /// 終わりの印が来ないまま、最後の小片からこの時間がたったら、そろっている分で確定する
    public static let timeoutMS: Int64 = 30 * 60 * 1000

    public enum Status: Sendable, Equatable {
        case collecting
        /// 終わりの印の番号（`lastIndex`）まで全部そろった
        case complete
        /// そろわないまま、最後の小片から`timeoutMS`がたった
        case timedOut
    }

    private var received: Set<Int> = []
    public private(set) var lastIndex: Int?
    /// 最後に新しい小片を受け取った時刻（epoch ms）。重複は延ばさない
    public private(set) var lastChunkAtMS: Int64?
    /// 終わりの印だけが先に届き、小片がまだ無い時の、時間切れの起点
    private var endMarkAtMS: Int64?

    public init() {}

    /// 昇順の、受け取った小片の番号
    public var orderedIndexes: [Int] { received.sorted() }

    /// 終わりの印の番号までの欠番。印が無ければ、受け取った最大の番号までの欠番
    public var missingIndexes: [Int] {
        guard let top = lastIndex ?? received.max() else { return [] }
        return (0...top).filter { !received.contains($0) }
    }

    public func contains(index: Int) -> Bool { received.contains(index) }

    /// 新しい小片ならtrue。重複はfalseで、何も変えない
    @discardableResult
    public mutating func accept(index: Int, atMS: Int64) -> Bool {
        guard received.insert(index).inserted else { return false }
        lastChunkAtMS = max(lastChunkAtMS ?? atMS, atMS)
        return true
    }

    /// 終わりの印。複数届いたら、番号が大きい方を採る
    public mutating func accept(end: WatchRecordingEnd, atMS: Int64) {
        lastIndex = max(lastIndex ?? end.lastIndex, end.lastIndex)
        endMarkAtMS = max(endMarkAtMS ?? atMS, atMS)
    }

    public func status(nowMS: Int64) -> Status {
        if lastIndex != nil, missingIndexes.isEmpty { return .complete }
        if let origin = lastChunkAtMS ?? endMarkAtMS, nowMS - origin >= Self.timeoutMS { return .timedOut }
        return .collecting
    }
}

/// Watchの収録をiPhoneの収録として保存する時のprefix（`yyyy-MM-dd_HHmmss-watch`）
public enum WatchRecordingPrefix {
    public static let mark = "watch"

    /// 時刻はWatchの収録の開始（session id）にする。小片が順不同で届いても、同じ収録は同じprefixになる。
    /// `taken`が真なら使えないので、1秒ずつ送る
    public static func make(startMS: Int64, timeZone: TimeZone, taken: (String) -> Bool) -> String {
        var date = Date(timeIntervalSince1970: Double(startMS) / 1000)
        var prefix = SessionStore.prefix(for: date, timeZone: timeZone, mark: mark)
        while taken(prefix) {
            date.addTimeInterval(1)
            prefix = SessionStore.prefix(for: date, timeZone: timeZone, mark: mark)
        }
        return prefix
    }
}
