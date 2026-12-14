import Foundation

extension CaptureSessionPaths {
    /// 確定処理の結果。`notetaked finalize`が書く
    public static func finalizeResultURL(sessionDirectory: URL) -> URL {
        sessionDirectory.appendingPathComponent("finalize.json")
    }

    /// 自動の再試行で失敗した回数。serveが書く
    public static func finalizeAttemptsURL(sessionDirectory: URL) -> URL {
        sessionDirectory.appendingPathComponent("finalize-attempts")
    }
}
