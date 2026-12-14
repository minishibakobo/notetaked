import Foundation
import NotetakeCore

/// 1系統の一括認識。本物は`SystemBatchRecognizer`（Speech）で、Speechが使えない環境（iOSシミュレーター）のテストは固定の結果を返す偽物にする。
/// 結果の時刻は音声の先頭からのms
public protocol BatchRecognizer: Sendable {
    func recognize(
        source: MappedPCMSampleSource, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscribedPhrase]
}
