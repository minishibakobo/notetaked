import Foundation

/// sourceごとの`retrying`が続き始めた時刻。statusは変化した時にしか届かないので、
/// 10秒続いたかはstatusの到着ではなく時刻で決める。そのために開始時刻と理由を持つ
public struct CaptureRetryTracker: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var sinceMS: Int64
        public var reason: String?
    }

    var entries: [Source: Entry] = [:]

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }
}
