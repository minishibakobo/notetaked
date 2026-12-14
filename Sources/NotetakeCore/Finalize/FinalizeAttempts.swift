import Foundation

/// `finalize-attempts`。自動の再試行で失敗した回数をserveの再起動をまたいで残す
public enum FinalizeAttempts {
    /// ファイルが無ければ0。数として読めなければthrowする
    public static func read(sessionDirectory: URL) throws -> Int {
        let url = CaptureSessionPaths.finalizeAttemptsURL(sessionDirectory: sessionDirectory)
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return 0
        }
        guard let count = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)), count >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return count
    }

    public static func write(_ count: Int, sessionDirectory: URL) throws {
        try AtomicFile.write(
            Data("\(count)\n".utf8), to: CaptureSessionPaths.finalizeAttemptsURL(sessionDirectory: sessionDirectory))
    }

    public static func clear(sessionDirectory: URL) {
        try? FileManager.default.removeItem(
            at: CaptureSessionPaths.finalizeAttemptsURL(sessionDirectory: sessionDirectory))
    }
}
