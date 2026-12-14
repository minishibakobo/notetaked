#if canImport(Speech)
import AVFoundation
import CoreMedia
import Foundation
import NotetakeCore
import Speech

/// 生音声の全sampleを先頭から認識し、確定した結果ごとにrun（時間範囲付きのテキスト片）を返す。
/// Speechが使えない環境のテストは、`BatchRecognizer`の偽物へ差し替える
@available(macOS 26, iOS 26, *)
struct SystemBatchRecognizer: BatchRecognizer {
    let locale: Locale
    /// `.speech`は`SpeechTranscriber`（S）、`.dictation`は`DictationTranscriber`（D）
    let engine: FusionCandidate.Engine

    /// 時刻は音声の先頭からのms。`progress`は読み終えた割合（0...1）
    func recognize(
        source: MappedPCMSampleSource, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [TranscribedPhrase] {
        // 一度もsampleを渡さないfinalizeは無音入力でハングするため、空の音声は認識しない
        guard source.sampleCount > 0 else { return [] }
        switch engine {
        case .speech:
            let module = SystemLiveRecognizer.makeTranscriber(locale: locale, reportingOptions: [])
            return try await analyze(module: module, source: source, progress: progress) {
                try await Self.collectPhrases(module.results) {
                    SystemLiveRecognizer.makePiece(from: $0, origin: Self.origin)
                }
            }
        case .dictation:
            // 確定を細かく切る`frequentFinalization`は、Sの確定と時刻で組にする粒度を揃えるため（ライブと同じ設定）
            let module = SystemLiveRecognizer.makeDictationTranscriber(locale: locale)
            return try await analyze(module: module, source: source, progress: progress) {
                try await Self.collectPhrases(module.results) {
                    SystemLiveRecognizer.makePiece(from: $0, origin: Self.origin)
                }
            }
        }
    }

    /// 結果の型は`SpeechTranscriber`と`DictationTranscriber`で別なので、`TranscriptPiece`への変換だけを呼び出し側から受ける
    private static func collectPhrases<Results: AsyncSequence>(
        _ results: Results, pieceOf: (Results.Element) -> TranscriptPiece
    ) async throws -> [TranscribedPhrase] where Results.Element: Sendable {
        var phrases: [TranscribedPhrase] = []
        for try await result in results {
            let piece = pieceOf(result)
            guard piece.isFinal else { continue }
            phrases.append(phrase(of: piece))
        }
        return phrases
    }

    /// 時刻を音声の先頭からのmsにするため、originはepoch 0
    private static let origin = Date(timeIntervalSince1970: 0)

    private static func phrase(of piece: TranscriptPiece) -> TranscribedPhrase {
        TranscribedPhrase(runs: piece.runs, confidence: piece.confidence)
    }

    private func analyze(
        module: any SpeechModule, source: MappedPCMSampleSource, progress: @escaping @Sendable (Double) -> Void,
        collect: @escaping @Sendable () async throws -> [TranscribedPhrase]
    ) async throws -> [TranscribedPhrase] {
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SystemRecognizerError.noCompatibleAudioFormat
        }
        // 生音声と認識の入力のsample rateが同じ前提で、時刻をsample番号へ直している
        guard format.sampleRate == Double(CapturePCM.sampleRate) else {
            throw SystemRecognizerError.unsupportedSampleRate(format.sampleRate)
        }
        let analyzer = SpeechAnalyzer(modules: [module])
        let inputs = PCMChunkSequence(
            source: source, targetSampleRate: format.sampleRate, targetCommonFormat: format.commonFormat,
            progress: progress)
        // `collector`は構造化されていないTaskで、親の取り消しが届かない。継続の打ち切りでanalyzerごと止めるため、
        // 取り消しの通知で両方へ伝える（伝えないと、取り消しに応じずに完走するか、`collector.value`で待ち続ける）
        let collector = Task { try await collect() }
        return try await withTaskCancellationHandler {
            do {
                try await analyzer.start(inputSequence: inputs)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                collector.cancel()
                await analyzer.cancelAndFinishNow()
                // Speechが取り消しを自分のerror型で返しても、取り消しとして上へ伝える
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
            return try await collector.value
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
#endif
