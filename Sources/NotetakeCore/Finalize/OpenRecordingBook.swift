import Foundation

/// 今まさに開いているマイクの収録（ライブの書き手が書き続けている）のprefixの控え。
/// 「直前に使ったprefix」のような途中経過の値でなく、開いたliveSessionのprefixそのものを持つので、
/// 停止の直後に次の収録を始めても、止めた収録は閉じた扱いになり、開始の途中（まだprefixが無い間）はどれも開いていない
public struct OpenRecordingBook: Sendable, Equatable {
    private var prefixes: Set<String> = []

    public init() {}

    /// liveSessionを開く前に呼ぶ（開く途中の`session.json`の書き込みを、開いている収録として見せるため）
    public mutating func opened(_ prefix: String) { prefixes.insert(prefix) }

    /// liveSessionを閉じ終えた、または開けなかった時
    public mutating func closed(_ prefix: String) { prefixes.remove(prefix) }

    public func contains(_ prefix: String) -> Bool { prefixes.contains(prefix) }
}
