import Foundation

/// `.meta.jsonl`の新しい行を読む。改行で終わっていない最後の行は次回へ回す。
/// 解釈できない行は、書き手が書きかけで落ちた行なので飛ばす
public final class MetaTailReader {
    public let url: URL
    private var offset: UInt64 = 0
    private var handle: FileHandle?

    public init(url: URL) {
        self.url = url
    }

    deinit {
        try? handle?.close()
    }

    public func readNew() throws -> [CaptureMetaLine] {
        if handle == nil {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            handle = try FileHandle(forReadingFrom: url)
        }
        guard let handle else { return [] }
        try handle.seek(toOffset: offset)
        guard let data = try handle.readToEnd(), let lastNewline = data.lastIndex(of: 0x0A) else { return [] }
        let complete = data[data.startIndex...lastNewline]
        offset += UInt64(complete.count)
        return String(decoding: complete, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { try? CaptureMetaLine.decode(line: String($0)) }
    }
}
