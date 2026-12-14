import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine

struct EvalRow: Codable, Equatable {
    var fixture: String
    var layer: String
    /// 文を持たない層（`live-L0`は時刻だけ）はnil
    var cer: Double?
    var firstTextMS: Int?
    var finalLagMS: Int?
    /// 正解が空のfixtureで、空でない暫定文（L0）が何回届いたか。正解が空でないfixtureと、`live-L0`以外の層はnil
    var emptyRefVolatileCount: Int?

    // 値が無い列（batchの時間）も、JSONでキーごと消さずnullで出す。列の有無で形が変わらないようにするため
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fixture, forKey: .fixture)
        try container.encode(layer, forKey: .layer)
        try container.encode(cer, forKey: .cer)
        try container.encode(firstTextMS, forKey: .firstTextMS)
        try container.encode(finalLagMS, forKey: .finalLagMS)
        try container.encode(emptyRefVolatileCount, forKey: .emptyRefVolatileCount)
    }

    static func render(_ rows: [EvalRow], json: Bool) throws -> String {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(rows), as: UTF8.self)
        }
        return rows.map { row in
            let cer = row.cer.map { String(format: "%.4f", $0) } ?? "-"
            let first = row.firstTextMS.map(String.init) ?? "-"
            let lag = row.finalLagMS.map(String.init) ?? "-"
            let phantom = row.emptyRefVolatileCount.map(String.init) ?? "-"
            return "\(row.fixture)\t\(row.layer)\t\(cer)\t\(first)\t\(lag)\t\(phantom)"
        }.joined(separator: "\n")
    }
}

/// 同じ測定を繰り返した時の、平均と最小・最大
struct EvalStat: Codable, Equatable {
    var mean: Double
    var min: Double
    var max: Double

    /// 値が1つも無ければnil
    init?(_ values: [Double]) {
        guard let first = values.first else { return nil }
        mean = values.reduce(0, +) / Double(values.count)
        min = values.reduce(first, Swift.min)
        max = values.reduce(first, Swift.max)
    }
}

/// `--repeat N`の、1つのfixtureと層の組についての集計。値が取れた回だけで平均する（`runs`は測った回数）
struct EvalSummaryRow: Codable, Equatable {
    var fixture: String
    var layer: String
    var runs: Int
    var cer: EvalStat?
    var firstTextMS: EvalStat?
    var finalLagMS: EvalStat?
    var emptyRefVolatileCount: EvalStat?

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(fixture, forKey: .fixture)
        try container.encode(layer, forKey: .layer)
        try container.encode(runs, forKey: .runs)
        try container.encode(cer, forKey: .cer)
        try container.encode(firstTextMS, forKey: .firstTextMS)
        try container.encode(finalLagMS, forKey: .finalLagMS)
        try container.encode(emptyRefVolatileCount, forKey: .emptyRefVolatileCount)
    }

    /// `runs`は1回の測定ごとの行の並び。fixtureと層の組を、最初に現れた順に集計する
    static func summarize(_ runs: [[EvalRow]]) -> [EvalSummaryRow] {
        var order: [String] = []
        var grouped: [String: [EvalRow]] = [:]
        for row in runs.joined() {
            let key = "\(row.fixture)\t\(row.layer)"
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(row)
        }
        return order.compactMap { key -> EvalSummaryRow? in
            guard let rows = grouped[key], let first = rows.first else { return nil }
            return EvalSummaryRow(
                fixture: first.fixture, layer: first.layer, runs: rows.count,
                cer: EvalStat(rows.compactMap(\.cer)),
                firstTextMS: EvalStat(rows.compactMap { $0.firstTextMS.map(Double.init) }),
                finalLagMS: EvalStat(rows.compactMap { $0.finalLagMS.map(Double.init) }),
                emptyRefVolatileCount: EvalStat(rows.compactMap { $0.emptyRefVolatileCount.map(Double.init) }))
        }
    }

    /// タブ区切りで`<fixture> <layer> <runs> <cer 平均 最小 最大> <firstTextMS 平均 最小 最大> <finalLagMS 平均 最小 最大> <暫定文の数の平均>`
    static func render(_ rows: [EvalSummaryRow], json: Bool) throws -> String {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(rows), as: UTF8.self)
        }
        func stat(_ value: EvalStat?, _ format: String) -> [String] {
            guard let value else { return ["-", "-", "-"] }
            return [value.mean, value.min, value.max].map { String(format: format, $0) }
        }
        return rows.map { row in
            let phantom = row.emptyRefVolatileCount.map { String(format: "%.1f", $0.mean) } ?? "-"
            let columns =
                [row.fixture, row.layer, String(row.runs)] + stat(row.cer, "%.4f") + stat(row.firstTextMS, "%.0f")
                + stat(row.finalLagMS, "%.0f") + [phantom]
            return columns.joined(separator: "\t")
        }.joined(separator: "\n")
    }
}
