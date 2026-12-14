import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine

/// 話者分離の1設定と1fixtureの組の結果
struct DiarizeEvalRow: Codable, Equatable {
    var fixture: String
    var layer: String
    var der: Double
    var speakers: Int
    var referenceSpeakers: Int
    var realtimeFactor: Double
    var missSeconds: Double
    var falseAlarmSeconds: Double
    var confusionSeconds: Double

    static func render(_ rows: [DiarizeEvalRow], json: Bool) throws -> String {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            return String(decoding: try encoder.encode(rows), as: UTF8.self)
        }
        return rows.map { row in
            "\(row.fixture)\t\(row.layer)\t\(String(format: "%.4f", row.der))\t\(row.speakers)/\(row.referenceSpeakers)\t\(String(format: "%.1f", row.realtimeFactor))"
        }.joined(separator: "\n")
    }
}
