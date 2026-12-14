import Foundation

/// 収録後の確定の仕事1件。MacとiPhoneの順番待ち（`FinalizeJobQueue`）が同じ形で持つ
public struct FinalizeJob: Equatable, Sendable {
    public var prefix: String
    public var kind: FinalizeJobKind
    /// 話者の人数の目標。人数を指定した確定し直しだけが持つ
    public var speakers: Int?
    /// 手動の確定し直し。失敗しても自動の再試行の回数に数えない
    public var manual: Bool

    public init(prefix: String, kind: FinalizeJobKind = .full, speakers: Int? = nil, manual: Bool = false) {
        self.prefix = prefix
        self.kind = kind
        self.speakers = speakers
        self.manual = manual
    }

    /// 継続が打ち切られた仕事を順番待ちへ戻す時の形。一段目が済んでいれば二段目だけにし、
    /// 二段目だけの仕事は人数の指定も手動の扱いも使わない（どちらも一段目の失敗の数え方にだけ効くため）
    public func afterInterruption(firstStageDone: Bool) -> FinalizeJob {
        var resumed = self
        resumed.kind = kind.afterInterruption(firstStageDone: firstStageDone)
        if resumed.kind == .fuseOnly {
            resumed.speakers = nil
            resumed.manual = false
        }
        return resumed
    }
}
