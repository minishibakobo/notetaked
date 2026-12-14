import Foundation
import NotetakeCore
import NotetakeEngine

/// iPhone appの収録の置き場所と、収録の一覧。
/// 読み物・記録は`Documents/<prefix>.*`（「ファイル」appから見える。Macと同じ形式）、
/// 生音声は`Library/Application Support/Notetake/capture/<prefix>/`（L3の入力。利用者には見せない）
enum MobileRecordingStore {
    /// prefixに付けるiPhoneの印。Macの収録と区別し、日付の並びは保つ
    static let deviceMark = "iphone"

    static func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// `Application Support/Notetake`。用語集（`glossary.json`）と生音声（`capture/`）を置く
    static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Notetake", isDirectory: true)
    }

    static func captureRoot() -> URL {
        supportDirectory().appendingPathComponent("capture", isDirectory: true)
    }

    static func captureDirectory(prefix: String) -> URL {
        captureRoot().appendingPathComponent(prefix, isDirectory: true)
    }

    /// `2026-12-11_153045-iphone`。`excluding`と同じ秒に当たったら、開始時刻を1秒ずつ送って重ならないようにする
    /// （開始と区切りが同じ秒に重なっても、prefixが衝突しない）
    static func makePrefix(date: Date, excluding last: String?) -> String {
        var date = date
        while SessionStore.prefix(for: date, timeZone: .current, mark: deviceMark) == last {
            date.addTimeInterval(1)
        }
        return SessionStore.prefix(for: date, timeZone: .current, mark: deviceMark)
    }

    /// `Documents`の収録を新しい順に。生音声の有無は`capture/<prefix>/`の`*.pcm`で判断する
    /// （一段目が済んで7日を過ぎると生音声は消え、人数を指定した確定し直しはできなくなる）
    static func entries(documents: URL = documentsDirectory(), captureRoot: URL = captureRoot()) -> [RecordingEntry] {
        RecordingCatalog.scan(outputDirectory: documents).map { entry in
            var entry = entry
            entry.hasRawAudio = StandaloneFinalizer.hasRawAudio(prefix: entry.prefix, captureRoot: captureRoot)
            return entry
        }
    }

    /// 収録の読み物（`<prefix>.<suffix>`）。無ければnil
    static func text(prefix: String, suffix: String, documents: URL = documentsDirectory()) -> String? {
        try? String(contentsOf: documents.appendingPathComponent("\(prefix).\(suffix)"), encoding: .utf8)
    }

    /// 共有シートへ渡す、収録の読み物のファイル。無ければnil
    static func fileURL(prefix: String, suffix: String, documents: URL = documentsDirectory()) -> URL? {
        let url = documents.appendingPathComponent("\(prefix).\(suffix)")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
