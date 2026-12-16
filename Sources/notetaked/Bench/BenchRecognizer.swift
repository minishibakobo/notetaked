#if canImport(Speech)
import NotetakeEngine

/// `bench`が認識器を同じ手順で扱うための口。結果のsequenceの失敗は`LiveRecognizer`に無いので足す
@available(macOS 26, iOS 26, *)
protocol BenchRecognizer: LiveRecognizer {
    func resultsError() async -> Error?
}

@available(macOS 26, iOS 26, *)
extension SystemLiveRecognizer: BenchRecognizer {}
#endif
