import Foundation

/// 発話ごとの最初の暫定（L0）が出た時刻の計測の1行（JSON Lines）。issue #29の「話してから最初の文字まで」を測る元になる。
/// 本文は持たない: 端末の外へ取り出すfileに、発話の本文を残さないため字数だけにする
public struct FirstVolatileRecord: Codable, Sendable, Equatable {
    public var atMS: Int64
    public var source: Source
    public var chars: Int

    public init(atMS: Int64, source: Source, chars: Int) {
        self.atMS = atMS
        self.source = source
        self.chars = chars
    }

    private enum CodingKeys: String, CodingKey {
        case atMS = "at"
        case source
        case chars
    }

    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

/// 「各発話の最初の暫定か」の判定。sourceごとに、発話が足された後の最初の暫定だけを拾う。
/// 暫定は文字が伸びるたびに届くので、毎回記録すると「最初の文字が出るまで」でなく更新の頻度を測ってしまう。
/// 収録ごとに作り直す（収録をまたいで持ち越さない）
public struct FirstVolatileMarker: Sendable, Equatable {
    /// 次の暫定を「最初」とみなすsource。収録の始まりは、どのsourceも最初の暫定を待つ
    private var waiting: Set<Source> = Set(Source.allCases)

    public init() {}

    /// 暫定が届いた。最初の暫定なら記録を返す。空白だけの暫定は文字が無いので数えず、待ちを続ける
    public mutating func volatileArrived(text: String, source: Source, atMS: Int64) -> FirstVolatileRecord? {
        let chars = text.trimmingCharacters(in: .whitespacesAndNewlines).count
        guard chars > 0, waiting.contains(source) else { return nil }
        waiting.remove(source)
        return FirstVolatileRecord(atMS: atMS, source: source, chars: chars)
    }

    /// 発話が足された。そのsourceの次の暫定が、次の発話の最初になる
    public mutating func utteranceAdded(source: Source) {
        waiting.insert(source)
    }
}
