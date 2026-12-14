import Foundation
import NotetakeCore

/// 1系統の認識が音声に追いついていないかの判定。
/// 結果が届いた時に「流した音声の末尾 - その結果の終わり」を見て、10秒を超えた状態が30秒続いたら降格を勧める。
/// 結果が届かない間は見ない。無音は結果が出ないだけで、遅れではないため。
/// 前の結果から`maxGapMS`より空いて届いた結果は、遅れが続いていた証拠にしない（無音を挟んだ2つの結果を
/// 「30秒遅れ続けた」と数えて、無音明けに降格しないため）
struct LagJudge: Sendable {
    let thresholdMS: Int64
    let holdMS: Int64
    let maxGapMS: Int64
    private var laggingSinceMS: Int64?
    private var lastObservedMS: Int64?

    init(thresholdMS: Int64 = 10_000, holdMS: Int64 = 30_000, maxGapMS: Int64 = 10_000) {
        self.thresholdMS = thresholdMS
        self.holdMS = holdMS
        self.maxGapMS = maxGapMS
    }

    /// 降格すべきなら true
    mutating func observe(fedEndMS: Int64, resultEndMS: Int64, nowMS: Int64) -> Bool {
        defer { lastObservedMS = nowMS }
        guard fedEndMS - resultEndMS > thresholdMS else {
            laggingSinceMS = nil
            return false
        }
        if let last = lastObservedMS, nowMS - last > maxGapMS {
            laggingSinceMS = nil
        }
        let since = laggingSinceMS ?? nowMS
        laggingSinceMS = since
        return nowMS - since >= holdMS
    }
}
