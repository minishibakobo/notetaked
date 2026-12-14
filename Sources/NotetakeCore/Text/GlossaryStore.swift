import Foundation

/// 設定の`glossary.json`のうち、用語（`terms`）の読み書き。設定画面（Core以外に依存しないmac app）と`serve`が同じ形を使う。
/// 話者の名前（`speakerNames`）など、他のkeyは書き換えない
public enum GlossaryStore {
    /// 既定の置き場所。`serve`の`--glossary`で上書きできる
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Notetake/glossary.json")
    }

    /// ファイルが無ければ空。JSONとして読めなければthrowする
    public static func readTerms(from url: URL) throws -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (object["terms"] as? [String]) ?? []
    }

    /// `terms`だけを差し替えて書く。他のkeyと、親ディレクトリが無ければ作る
    public static func writeTerms(_ terms: [String], to url: URL) throws {
        var object: [String: Any] = [:]
        if let data = try? Data(contentsOf: url), let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            object = existing
        }
        object["terms"] = terms
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    /// 1行1語の入力を語の配列にする。前後の空白と空行を除き、重複は最初の1つだけ残す
    public static func terms(fromLines text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static func lines(from terms: [String]) -> String {
        terms.joined(separator: "\n")
    }
}
