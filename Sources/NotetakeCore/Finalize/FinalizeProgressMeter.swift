import Foundation

/// 一段目の進み具合を1つの割合にまとめる。sourceごとに「文字起こし」と「話者分離」が並行に進むので、
/// 全部の割合の平均を取る（どれかが先に終わっても割合は戻らない）
public struct FinalizeProgressMeter: Sendable, Equatable {
    private struct Key: Hashable, Sendable {
        var source: Source
        var stage: FinalizeProgress.Stage
    }

    private var fractions: [Key: Double]

    public init(sources: [Source]) {
        fractions = [:]
        for source in sources {
            fractions[Key(source: source, stage: .transcribe)] = 0
            fractions[Key(source: source, stage: .diarize)] = 0
        }
    }

    /// 割合は下がらない（認識側が値を巻き戻して報告しても、進み具合の表示は戻さない）
    public mutating func update(source: Source, stage: FinalizeProgress.Stage, fraction: Double) {
        let key = Key(source: source, stage: stage)
        let clamped = min(1, max(0, fraction))
        fractions[key] = max(fractions[key] ?? 0, clamped)
    }

    /// 0...1。対象のsourceが無ければ1
    public var fraction: Double {
        guard !fractions.isEmpty else { return 1 }
        return fractions.values.reduce(0, +) / Double(fractions.count)
    }
}
