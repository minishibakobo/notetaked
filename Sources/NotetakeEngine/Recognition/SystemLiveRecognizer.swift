#if canImport(Speech)
import AVFoundation
import CoreMedia
import Foundation
import NotetakeCore
import Speech

@available(macOS 26, iOS 26, *)
public actor SystemLiveRecognizer: LiveRecognizer {
    /// SpeechTranscriber.supportedLocales に無ければ throw。installedLocales に無ければ AssetInventory.assetInstallationRequest(supporting:) → downloadAndInstall()
    public static func ensureAssets(locale: Locale) async throws {
        let target = locale.identifier(.bcp47)
        let supported = await SpeechTranscriber.supportedLocales
        guard supported.contains(where: { $0.identifier(.bcp47) == target }) else {
            throw SystemRecognizerError.unsupportedLocale(locale)
        }

        let installed = await SpeechTranscriber.installedLocales
        guard !installed.contains(where: { $0.identifier(.bcp47) == target }) else {
            return
        }
        try await install(Self.makeTranscriber(locale: locale), locale: locale)
    }

    /// `DictationTranscriber`の資産。2系統のライブ認識（`DualLiveRecognizer`）が使う
    public static func ensureDictationAssets(locale: Locale) async throws {
        let target = locale.identifier(.bcp47)
        let supported = await DictationTranscriber.supportedLocales
        guard supported.contains(where: { $0.identifier(.bcp47) == target }) else {
            throw SystemRecognizerError.unsupportedLocale(locale)
        }

        let installed = await DictationTranscriber.installedLocales
        guard !installed.contains(where: { $0.identifier(.bcp47) == target }) else {
            return
        }
        try await install(Self.makeDictationTranscriber(locale: locale), locale: locale)
    }

    private static func install(_ module: any SpeechModule, locale: Locale) async throws {
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [module])
        else {
            return
        }
        FileHandle.standardError.write(
            Data("downloading \(locale.identifier) speech assets…\n".utf8))
        try await request.downloadAndInstall()
    }

    /// ライブの文字起こしは暫定の結果（`.volatileResults`）も受け取る。`.fastResults`で最初の文字が約11.5秒から約1秒、
    /// 確定の遅れが約3〜11秒から約0.4〜1.1秒になる（spike）。一括の文字起こしは確定した結果だけ受け取る
    public static func makeTranscriber(
        locale: Locale,
        reportingOptions: Set<SpeechTranscriber.ReportingOption> = [.volatileResults, .fastResults]
    ) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: reportingOptions,
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    /// `.frequentFinalization`が無いと、短い発話の確定が入力を閉じるまで届かない（spike）。
    /// `.alternativeTranscriptions`は付けない。確定が小片に分かれ、合成のCERも改善しなかった
    public static func makeDictationTranscriber(locale: Locale) -> DictationTranscriber {
        DictationTranscriber(
            locale: locale,
            contentHints: [],
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: [.audioTimeRange, .transcriptionConfidence]
        )
    }

    private let analyzer: SpeechAnalyzer
    /// moduleの結果をpieceにして`sink`へ渡し続ける。moduleごとにresultの型が違うので、型を知る側がここへ閉じ込める
    private let consume: @Sendable (@Sendable (TranscriptPiece) -> Void) async throws -> Void
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    /// The error (if any) that ended the results-consumption loop in
    /// `start()`. Recorded here so `finish()` can surface it instead of
    /// silently swallowing it.
    private var resultsLoopError: Error?
    /// フィードされたフレーム数。0のままfinish()が呼ばれた場合、
    /// finalizeAndFinishThroughEndOfInput()は無音入力に対してハングするため、
    /// cancelAndFinishNow()で即座に終わらせる。
    /// UInt64（AVAudioFrameCountはUInt32のため、48kHzで約24.8時間の収録で
    /// overflowしうる。複数日にまたがる長時間収録に対応するためUInt64にする）。
    private var fedFrames: UInt64 = 0
    /// start()が返すAsyncStream<TranscriptPiece>を消費するresults-consumption task。
    /// cancelAndFinishNow()を呼んでも transcriber.results シーケンスが自然には終わらない
    /// ケースがあるため、finish()が強制終了経路を取った際にpiecesContinuationを直接finish
    /// して確実にstreamを閉じる。
    private var resultsTask: Task<Void, Never>?
    private var piecesContinuation: AsyncStream<TranscriptPiece>.Continuation?

    /// SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
    public nonisolated let inputFormat: AVAudioFormat

    /// `reportingOptions`の既定は本番のライブと同じ。認識器の設定を比べる`bench`だけが変える
    public init(
        locale: Locale, origin: Date,
        reportingOptions: Set<SpeechTranscriber.ReportingOption> = [.volatileResults, .fastResults]
    ) async throws {
        let transcriber = Self.makeTranscriber(locale: locale, reportingOptions: reportingOptions)
        guard
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [
                transcriber
            ])
        else {
            throw SystemRecognizerError.noCompatibleAudioFormat
        }
        self.analyzer = SpeechAnalyzer(modules: [transcriber])
        self.inputFormat = format
        self.consume = { sink in
            for try await result in transcriber.results {
                sink(Self.makePiece(from: result, origin: origin))
            }
        }
    }

    /// `DictationTranscriber`版。2系統のライブ認識でDとして使う
    public init(dictationLocale locale: Locale, origin: Date) async throws {
        let transcriber = Self.makeDictationTranscriber(locale: locale)
        guard
            let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [
                transcriber
            ])
        else {
            throw SystemRecognizerError.noCompatibleAudioFormat
        }
        self.analyzer = SpeechAnalyzer(modules: [transcriber])
        self.inputFormat = format
        self.consume = { sink in
            for try await result in transcriber.results {
                sink(Self.makePiece(from: result, origin: origin))
            }
        }
    }

    /// analyzer.start(inputSequence:) し、結果をTranscriptPieceに変換して流す
    public func start() async throws -> AsyncStream<TranscriptPiece> {
        let (inputStream, inputContinuation) = AsyncStream<AnalyzerInput>.makeStream()
        self.inputContinuation = inputContinuation
        try await analyzer.start(inputSequence: inputStream)

        let consume = self.consume
        let (stream, continuation) = AsyncStream<TranscriptPiece>.makeStream()
        self.piecesContinuation = continuation
        let task = Task {
            do {
                try await consume { continuation.yield($0) }
            } catch {
                // results sequence ended with an error; record it so
                // finish() can surface it, then end the stream.
                self.recordResultsLoopError(error)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        self.resultsTask = task
        return stream
    }

    private func recordResultsLoopError(_ error: Error) {
        if resultsLoopError == nil {
            resultsLoopError = error
        }
    }

    /// bufferStartTime = CMTime(value: sampleTime, timescale: Int32(inputFormat.sampleRate))
    public func feed(_ buffer: sending AVAudioPCMBuffer, at sampleTime: AVAudioFramePosition) {
        let bufferStartTime = CMTime(
            value: sampleTime, timescale: Int32(inputFormat.sampleRate))
        fedFrames += UInt64(buffer.frameLength)
        inputContinuation?.yield(AnalyzerInput(buffer: buffer, bufferStartTime: bufferStartTime))
    }

    /// 入力を閉じ finalizeAndFinishThroughEndOfInput() まで待つ。
    /// results消費loopで失敗が記録されていればそれをrethrowする。finalize自体が
    /// 失敗した場合は、loopの失敗（先に発生している）を優先してrethrowし、
    /// loopの失敗が無ければfinalizeの失敗をrethrowする。
    ///
    /// 一度もfeed()されていない場合、finalizeAndFinishThroughEndOfInput()は
    /// 無音入力に対してハングしうるため呼ばずcancelAndFinishNow()で即終了する。
    /// フレームが投入済みでも、finalizeが5秒以内に終わらなければタイムアウトとみなし
    /// cancelAndFinishNow()で打ち切る（タイムアウト自体はエラーにしない — それまでの
    /// finalは既にresultsループ経由で配送済みのため）。
    ///
    /// cancelAndFinishNow()を呼んでも transcriber.results シーケンスが自然には終わらない
    /// ことがあるため、この2つの強制終了経路では results-consumption task をcancelし、
    /// start()が返したAsyncStreamのcontinuationも直接finishして、piecesを読む側が待ち続けないようにする。
    public func finish() async throws {
        inputContinuation?.finish()

        if fedFrames == 0 {
            await analyzer.cancelAndFinishNow()
            resultsTask?.cancel()
            piecesContinuation?.finish()
            if let resultsLoopError {
                throw resultsLoopError
            }
            return
        }

        // finalizeAndFinishThroughEndOfInput()自体がキャンセルに応答しない可能性があるため、
        // TaskGroupのようにscope終了時に子taskの完了を暗黙に待つ構造は使わない。finalizeを
        // 独立したTaskで走らせ、5秒のTask.sleepと「先に終わった方」だけをAsyncStreamで受け取る
        // ことで、finalizeが残っていてもfinish()自体は5秒でreturnできるようにする。
        let finalizeTask = Task<Void, Error> {
            try await self.analyzer.finalizeAndFinishThroughEndOfInput()
        }
        let (signal, signalContinuation) = AsyncStream<Bool>.makeStream()
        let watcherTask = Task {
            _ = try? await finalizeTask.value
            signalContinuation.yield(true)
        }
        let timeoutTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            signalContinuation.yield(false)
        }

        var iterator = signal.makeAsyncIterator()
        let finishedInTime = await iterator.next() ?? false
        timeoutTask.cancel()
        watcherTask.cancel()

        if finishedInTime {
            do {
                try await finalizeTask.value
            } catch {
                throw resultsLoopError ?? error
            }
        } else {
            await analyzer.cancelAndFinishNow()
            resultsTask?.cancel()
            piecesContinuation?.finish()
            FileHandle.standardError.write(
                Data("transcriber: finalize timed out after 5s; cancelled\n".utf8))
        }
        if let resultsLoopError {
            throw resultsLoopError
        }
    }

    /// 結果のsequenceが失敗で終わっていれば、その失敗
    public func resultsError() -> Error? {
        resultsLoopError
    }

    /// 入力を閉じ、確定していない発話を待たずに終える。収録の停止と区切りで使う
    public func cancel() async {
        inputContinuation?.finish()
        await analyzer.cancelAndFinishNow()
        resultsTask?.cancel()
        piecesContinuation?.finish()
    }

    public static func makePiece(from result: SpeechTranscriber.Result, origin: Date) -> TranscriptPiece {
        makePiece(text: result.text, range: result.range, isFinal: result.isFinal, origin: origin)
    }

    public static func makePiece(from result: DictationTranscriber.Result, origin: Date) -> TranscriptPiece {
        makePiece(text: result.text, range: result.range, isFinal: result.isFinal, origin: origin)
    }

    private static func makePiece(
        text: AttributedString, range: CMTimeRange, isFinal: Bool, origin: Date
    ) -> TranscriptPiece {
        let originMS = Int64((origin.timeIntervalSince1970 * 1000).rounded())
        let startMS = originMS + Int64((CMTimeGetSeconds(range.start) * 1000).rounded())
        let endMS = originMS + Int64((CMTimeGetSeconds(range.end) * 1000).rounded())

        var confidences: [Double] = []
        var runs: [TranscriptRun] = []
        for run in text.runs {
            if let confidence = run.transcriptionConfidence {
                confidences.append(confidence)
            }

            let runText = String(text[run.range].characters)
            guard !runText.isEmpty else { continue }

            let runStartMS: Int64
            let runEndMS: Int64
            if let audioTimeRange = run.audioTimeRange {
                runStartMS = originMS + Int64((CMTimeGetSeconds(audioTimeRange.start) * 1000).rounded())
                runEndMS = originMS + Int64((CMTimeGetSeconds(audioTimeRange.end) * 1000).rounded())
            } else {
                runStartMS = startMS
                runEndMS = endMS
            }
            runs.append(TranscriptRun(text: runText, startMS: runStartMS, endMS: runEndMS))
        }
        let confidence =
            confidences.isEmpty ? nil : confidences.reduce(0, +) / Double(confidences.count)

        return TranscriptPiece(
            text: String(text.characters),
            startMS: startMS,
            endMS: endMS,
            confidence: confidence,
            isFinal: isFinal,
            runs: runs
        )
    }
}
#endif
