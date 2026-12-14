import Foundation

public enum AppErrorKey {
    public static let daemon = "daemon"
    public static let polish = "polish"
    public static let loginItem = "loginItem"
    /// capture-daemonが応答していない、または新しい収録へ切り替えていない
    public static let captureDaemon = "captureDaemon"

    public static func capture(_ source: Source) -> String { "capture.\(source.rawValue)" }

    /// 取り込みが一定時間`retrying`のまま続いたsource。`capture`のkey（直近の失敗）とは別の原因なので分ける
    public static func captureRetrying(_ source: Source) -> String { "capture.\(source.rawValue).retrying" }

    /// serveが付けたkey。serveが再起動したらまとめて消せるよう、prefixで分ける
    public static func serve(_ key: String) -> String { "serve:\(key)" }
}
