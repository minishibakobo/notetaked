/// 標準出力に出す要約。本文は含めない（字数だけ）
struct BenchSummary: Sendable {
    var finalCount = 0
    var forcedCount = 0
    var finalChars = 0
    /// 結果が1件も届かなかった最長の間隔（ms）
    var longestGapMS: Int

    /// 間隔は、流し始め・各到着・音声の終わり（最後の到着が後ならそちら）を並べた隣り合う差の最大。
    /// forcedは打ち切りの後の終了処理で出るので、到着に数えない（数えると必ず無音の待ちの分だけ間隔が伸びる）
    init(rows: [BenchRow], audioEndMS: Int) {
        var arrivals: [Int] = []
        for row in rows {
            switch row.kind {
            case .final:
                finalCount += 1
                finalChars += row.text.count
                arrivals.append(row.receivedMS)
            case .forced:
                forcedCount += 1
                finalChars += row.text.count
            case .volatile:
                arrivals.append(row.receivedMS)
            }
        }
        let points = [0] + arrivals.sorted() + [max(audioEndMS, arrivals.max() ?? 0)]
        longestGapMS = zip(points, points.dropFirst()).map { $1 - $0 }.max() ?? 0
    }

    func line(engine: String) -> String {
        "\(engine)\tfinals=\(finalCount)\tforced=\(forcedCount)\tfinal_chars=\(finalChars)\tmax_gap_ms=\(longestGapMS)"
    }
}
