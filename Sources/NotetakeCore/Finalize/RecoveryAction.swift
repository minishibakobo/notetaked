import Foundation

public enum RecoveryAction: Equatable, Sendable {
    /// 確定処理を順番待ちへ入れる
    case finalize(prefix: String)
    /// 結果ファイルがあるのに取り込みが済んでいない。確定処理をやり直さず、結果を取り込む
    case importResult(prefix: String, run: Int)
    /// 取り込みは済んでいるが`final.md`が古い。`final.md`だけ書き直す
    case render(prefix: String)
    /// 一段目は済んでいるが、二段目（発話ごとの合成）が残っている。続きから合成し、`final.md`を書き直す
    case fuse(prefix: String)
}

extension RecoveryAction {
    public var prefix: String {
        switch self {
        case .finalize(let prefix), .importResult(let prefix, _), .render(let prefix), .fuse(let prefix): return prefix
        }
    }
}
