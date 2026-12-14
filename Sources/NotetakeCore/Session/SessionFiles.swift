import Foundation

/// 出力ディレクトリの、収録ごとのファイルの場所
public enum SessionFiles {
    public static func timedURL(prefix: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(prefix).timed.jsonl")
    }

    public static func finalURL(prefix: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(prefix).final.md")
    }

    /// 収録後の確定（L3）の、2系統の候補と合成の結果
    public static func candidatesURL(prefix: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(prefix).candidates.jsonl")
    }

    /// 確定し直しの一段目が書く、次の回の候補。一段目が成功してから`candidatesURL`と置き換える
    public static func nextCandidatesURL(prefix: String, directory: URL) -> URL {
        directory.appendingPathComponent("\(prefix).candidates.next.jsonl")
    }
}
