import Foundation

/// `<prefix>.candidates.jsonl`の1行。収録後の確定（L3）の発話1つぶんの、2系統の候補と合成の結果
public struct CandidatesLine: Codable, Sendable, Equatable {
    /// 確定版の発話のid（`final`の`seg`のid）
    public var utterance: UUID
    /// `SpeechTranscriber`の候補
    public var primary: FusionCandidate
    /// `DictationTranscriber`の候補
    public var secondaries: [FusionCandidate]
    /// 合成の結果。まだ合成していなければnil
    public var fused: CandidateFusion?

    public init(
        utterance: UUID, primary: FusionCandidate, secondaries: [FusionCandidate] = [], fused: CandidateFusion? = nil
    ) {
        self.utterance = utterance
        self.primary = primary
        self.secondaries = secondaries
        self.fused = fused
    }
}

/// `<prefix>.candidates.jsonl`の読み書き。
/// 最初に全行を原子的に書き、合成の結果は同じ発話の行を`fused`つきで末尾へ追記する（読む時は同じ発話の最後の行が勝つ）。
/// 追記の途中で落ちても、最後の壊れた行を飛ばして読める。全行を書き直さないのは、書き直しの途中で
/// 落ちると、済んだ合成を失うため
public enum CandidatesFile {
    /// 全行を原子的に書く（収録後の確定の一段目が、発話ぶんを一度に書く）
    public static func write(_ lines: [CandidatesLine], to url: URL) throws {
        var data = Data()
        for line in lines { data.append(try encode(line)) }
        try AtomicFile.write(data, to: url)
    }

    /// 1行を末尾へ足す。書き手が落ちて改行で終わっていない行は、先に改行で閉じる
    public static func append(_ line: CandidatesLine, to url: URL) throws {
        let data = try encode(line)
        let handle = try TimedFile.openForAppend(at: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
    }

    /// 確定し直しの一段目が書いた候補（`staging`）で、前回の`url`を原子的に置き換える。`staging`が無ければ何もしない
    /// （前回の取り込みで置き換え済み）。一段目が落ちた時に、前回の候補を失わないため、新しい候補は直接`url`へ書かない
    @discardableResult
    public static func promote(from staging: URL, to url: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: staging.path) else { return false }
        guard rename(staging.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return true
    }

    /// 発話ごとの最新の行を、初めて出た順に返す。ファイルが無ければ空。読めない行は飛ばす
    public static func read(from url: URL) throws -> [CandidatesLine] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let decoder = JSONDecoder()
        var order: [UUID] = []
        var latest: [UUID: CandidatesLine] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
            guard let decoded = try? decoder.decode(CandidatesLine.self, from: Data(line.utf8)) else { continue }
            if latest.updateValue(decoded, forKey: decoded.utterance) == nil { order.append(decoded.utterance) }
        }
        return order.compactMap { latest[$0] }
    }

    private static func encode(_ line: CandidatesLine) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(line)
        data.append(0x0A)
        return data
    }
}
