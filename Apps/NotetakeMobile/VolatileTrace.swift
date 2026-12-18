import Foundation
import NotetakeCore

/// 発話ごとの最初の暫定（L0）が出た時刻を`DiagnosticsStore.volatileLogURL(prefix:)`へ1行ずつ足す。
/// 書き込みは専用のserial queueで行い、MainActor（画面の更新）を待たせない。
/// 書けなくても収録は止めず、失敗は`Diag.log`へ1行だけ出す（本文は持たないので、logにも本文は出ない）
enum VolatileTrace {
    private static let queue = DispatchQueue(label: "io.github.bash0c7.notetake.volatile-trace", qos: .utility)

    static func record(_ record: FirstVolatileRecord, prefix: String) {
        queue.async { append(record, to: DiagnosticsStore.volatileLogURL(prefix: prefix)) }
    }

    private static func append(_ record: FirstVolatileRecord, to url: URL) {
        do {
            let line = try record.encodedLine() + "\n"
            if !FileManager.default.fileExists(atPath: url.path) {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    Diag.log("volatile-trace: \(url.lastPathComponent)を作れない")
                    return
                }
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            Diag.log("volatile-trace: 書き込みに失敗 \(error.localizedDescription)")
        }
    }
}
