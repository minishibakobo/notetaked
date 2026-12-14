import Foundation

public actor SessionStore {
    /// "yyyy-MM-dd_HHmmss"（en_US_POSIX、指定timeZone）。`mark`があれば`-<mark>`を後ろに付ける。
    /// 印はMac以外の端末の収録（iPhoneは`iphone`）に付け、日付の並びを保ったままMacの収録と区別する
    public static func prefix(for date: Date, timeZone: TimeZone, mark: String? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let base = formatter.string(from: date)
        guard let mark, !mark.isEmpty else { return base }
        return "\(base)-\(mark)"
    }

    /// `prefix(for:timeZone:)`の逆。"yyyy-MM-dd_HHmmss"ちょうどの形だけ読み、接尾辞付きや数字だけはnil
    public static func date(fromPrefix prefix: String, timeZone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        guard prefix.utf8.count == 17, let date = formatter.date(from: prefix) else { return nil }
        // 寛容な解釈（13月など）を、書き戻して同じになるものだけに絞る
        return formatter.string(from: date) == prefix ? date : nil
    }

    public nonisolated let prefix: String
    public nonisolated let liveURL: URL
    public nonisolated let timedURL: URL
    public nonisolated let finalURL: URL

    /// `live.txt`へ本文を足す発話のplatform。この端末が作る発話のplatform（Macは`mac`、iPhoneは`ios`）
    private let livePlatform: Platform
    private var liveHandle: FileHandle?
    private var timedHandle: FileHandle?

    public init(directory: URL, prefix: String, livePlatform: Platform = .mac) {
        self.prefix = prefix
        self.livePlatform = livePlatform
        self.liveURL = directory.appendingPathComponent("\(prefix).live.txt")
        self.timedURL = directory.appendingPathComponent("\(prefix).timed.jsonl")
        self.finalURL = directory.appendingPathComponent("\(prefix).final.md")
    }

    public init(directory: URL, start: Date, timeZone: TimeZone = .current, livePlatform: Platform = .mac) {
        self.init(
            directory: directory, prefix: SessionStore.prefix(for: start, timeZone: timeZone), livePlatform: livePlatform)
    }

    /// timed.jsonlへ `NDJSON.encode(record) + "\n"` を追記。`.segment`で`platform == livePlatform`なら live.txt へ `text + "\n"` も追記。ファイルは初回appendで作成、FileHandleは開いたまま保持
    public func append(_ record: Record) throws {
        let timedHandle = try openHandle(at: timedURL, cached: &timedHandle)
        try timedHandle.write(contentsOf: Data((try NDJSON.encode(record) + "\n").utf8))

        if case .segment(let segment) = record, segment.platform == livePlatform {
            let liveHandle = try openHandle(at: liveURL, cached: &liveHandle)
            try liveHandle.write(contentsOf: Data((segment.text + "\n").utf8))
        }
    }

    public func close() {
        try? timedHandle?.close()
        try? liveHandle?.close()
        timedHandle = nil
        liveHandle = nil
    }

    private func openHandle(at url: URL, cached: inout FileHandle?) throws -> FileHandle {
        if let handle = cached {
            return handle
        }
        let handle = try TimedFile.openForAppend(at: url)
        cached = handle
        return handle
    }
}
