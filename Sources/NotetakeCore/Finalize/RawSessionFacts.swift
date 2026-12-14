import Foundation

/// 起動時に生音声ディレクトリから読む、収録1つぶんの事実
public struct RawSessionFacts: Equatable, Sendable {
    public var prefix: String
    /// `session.json`を読めた
    public var hasSessionInfo: Bool
    /// `session.json`が示す出力ディレクトリに`<prefix>.timed.jsonl`がある
    public var timedExists: Bool
    /// `timed.jsonl`にある、このMacの`finalized`の記録のうち最新の回
    public var latestFinalizedRun: Int?
    /// `finalize.json`の回
    public var resultRun: Int?
    /// 自動の再試行で失敗した回数
    public var failureCount: Int
    /// `final.md`が`timed.jsonl`より古い、または無い
    public var finalIsStale: Bool
    /// 二段目（発話ごとの合成）の仕事が残っている。`candidates.jsonl`に、合成の結果が無い行か、
    /// L3の改訂が`timed.jsonl`に無い行がある
    public var fusionPending: Bool
    /// `fusionPending`に、modelが使えれば合成し直す`.kept(.unavailable)`の行を足した時も仕事が残っている
    public var fusionRetryable: Bool

    public init(
        prefix: String, hasSessionInfo: Bool = true, timedExists: Bool = true, latestFinalizedRun: Int? = nil,
        resultRun: Int? = nil, failureCount: Int = 0, finalIsStale: Bool = false,
        fusionPending: Bool = false, fusionRetryable: Bool = false
    ) {
        self.prefix = prefix
        self.hasSessionInfo = hasSessionInfo
        self.timedExists = timedExists
        self.latestFinalizedRun = latestFinalizedRun
        self.resultRun = resultRun
        self.failureCount = failureCount
        self.finalIsStale = finalIsStale
        self.fusionPending = fusionPending
        self.fusionRetryable = fusionPending || fusionRetryable
    }
}
