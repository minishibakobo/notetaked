import Foundation
import Security

/// `notetaked ctl`の送信を認めるための、appが起動のたびに作る使い捨てのtoken。
/// appが`CaptureStatePaths.controlTokenURL`へ0600で書き、`ctl`がそれを読んで命令に添える
public enum AppControlToken {
    public enum TokenError: Error {
        case randomGenerationFailed(OSStatus)
    }

    /// 32byteの暗号論的乱数を16進にした64文字
    public static func generate() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw TokenError.randomGenerationFailed(status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 0600で作った一時ファイルへ書いてからrenameする。書いた後にchmodする形にしないのは、
    /// その間に他のuserのprocessが読める瞬間ができてしまうため
    public static func write(_ token: String, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporaryURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard
            FileManager.default.createFile(
                atPath: temporaryURL.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600])
        else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard rename(temporaryURL.path, url.path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// 無い・読めない・空ならnil
    public static func read(from url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// appの終了時に消す。残すと、app無しで`ctl`が送れてしまい、送った先が無いことに気づけない
    public static func remove(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
