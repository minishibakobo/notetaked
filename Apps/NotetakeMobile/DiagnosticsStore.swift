import Foundation

/// 診断用のfile（Watchの状態・Watchの記録・実機gateの計測・最初の暫定の時刻）の置き場所。
/// `Documents`は「ファイル」appから見えてしまうので、利用者に見せない`Application Support`の下に置く。
/// 取り出す時は`devicectl device copy from --domain-type appDataContainer`で`Library/Application Support/Notetake/diagnostics`を指す
enum DiagnosticsStore {
    private static func ensured(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func directory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ensured(base.appendingPathComponent("Notetake/diagnostics", isDirectory: true))
    }

    static func watchStatusURL() -> URL {
        directory().appendingPathComponent("watch-status.json")
    }

    /// Watchから届いた記録（`obs`）と受領記録（`receipts-<device>.jsonl`）
    static func watchObsDirectory() -> URL {
        ensured(directory().appendingPathComponent("watch-obs", isDirectory: true))
    }

    static func relayTraceDirectory() -> URL {
        directory().appendingPathComponent("relay-trace", isDirectory: true)
    }

    /// 収録ごとの「最初の暫定が出た時刻」の記録（本文は持たない。`FirstVolatileRecord`）。`diagnostics/`の直下に置く
    static func volatileLogURL(prefix: String) -> URL {
        directory().appendingPathComponent("volatile-\(prefix).jsonl")
    }

    /// 以前`Documents`に置いていた診断fileを、`Application Support`の下へ移す。
    /// 移す先に既にあれば、古い方は消す（「ファイル」appに残さない）。移せなければ消さずに残す
    static func migrateFromDocuments(documents: URL = MobileRecordingStore.documentsDirectory()) {
        let moves: [(name: String, destination: URL)] = [
            ("watch-status.json", watchStatusURL()),
            ("watch-obs", directory().appendingPathComponent("watch-obs", isDirectory: true)),
            ("relay-trace", relayTraceDirectory()),
        ]
        let manager = FileManager.default
        for (name, destination) in moves {
            let source = documents.appendingPathComponent(name)
            guard manager.fileExists(atPath: source.path) else { continue }
            if manager.fileExists(atPath: destination.path) {
                try? manager.removeItem(at: source)
            } else {
                try? manager.moveItem(at: source, to: destination)
            }
        }
    }
}
