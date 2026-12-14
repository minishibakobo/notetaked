import Foundation

/// 「収録の話者」windowの一覧の1行
public struct RecordingEntry: Equatable, Sendable, Identifiable {
    public var prefix: String
    /// `<prefix>.speakers.json`の回。無ければ（従来の形式を含む）確定済みとして扱わない
    public var finalizedRun: Int?
    public var speakers: [SpeakersFile.Speaker]
    /// 生音声が残っている
    public var hasRawAudio: Bool

    public var id: String { prefix }

    /// 一覧に出す開始時刻（`2026-10-06 10:00:00`）。prefixの形でなければprefixをそのまま使う。
    /// `-iphone`のような端末の印が後ろに付いていても、時刻だけを出す
    public var title: String {
        let parts = prefix.split(separator: "_", maxSplits: 1)
        guard parts.count == 2 else { return prefix }
        let time = parts[1].prefix { $0 != "-" }
        guard time.count == 6 else { return prefix }
        return "\(parts[0]) \(time.prefix(2)):\(time.dropFirst(2).prefix(2)):\(time.suffix(2))"
    }

    /// prefixの後ろに付いた端末の印（`2026-12-11_153045-iphone`なら`iphone`）。Macの収録はnil
    public var deviceMark: String? {
        guard let underscore = prefix.firstIndex(of: "_"),
            let dash = prefix[underscore...].firstIndex(of: "-")
        else { return nil }
        let mark = prefix[prefix.index(after: dash)...]
        return mark.isEmpty ? nil : String(mark)
    }
}
