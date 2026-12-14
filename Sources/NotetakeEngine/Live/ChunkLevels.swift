import Foundation

/// `feed`に来た小片ごとの音量（dBFS）の短い履歴。暫定文の時間範囲に音があったかを引くための値で、
/// `LiveLayerState`へ値のまま渡す（actorにもSpeechにも依存しない）。時刻は`feed`の`sampleTime`を原点0とするms
struct ChunkLevels: Sendable {
    /// 暫定文は未確定の発話の分しか遡らない。長い独白でも足りるよう、直近2分だけ持つ
    static let retainMS: Int64 = 120_000

    private struct Chunk: Sendable {
        var startMS: Int64
        var endMS: Int64
        var dbfs: Double
    }

    private var chunks: [Chunk] = []

    init() {}

    mutating func append(startMS: Int64, endMS: Int64, dbfs: Double) {
        chunks.append(Chunk(startMS: startMS, endMS: endMS, dbfs: dbfs))
        let horizon = endMS - Self.retainMS
        if let firstKept = chunks.firstIndex(where: { $0.endMS > horizon }), firstKept > 0 {
            chunks.removeFirst(firstKept)
        }
    }

    /// 範囲に重なる小片の最大。重なる小片が無い（履歴に無い）時はnil
    func maxDBFS(fromMS: Int64, toMS: Int64) -> Double? {
        chunks.lazy.filter { $0.endMS > fromMS && $0.startMS < toMS }.map(\.dbfs).max()
    }
}
