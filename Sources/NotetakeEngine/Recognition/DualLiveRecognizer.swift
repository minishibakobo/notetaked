import AVFoundation
import Foundation
import NotetakeCore

/// 同じ音声をS（`SpeechTranscriber`）とD（`DictationTranscriber`）へ同時に流し、
/// L0（暫定）を即座に出し、Sの確定（L1）とDの確定を時刻で組にして合成へ渡せる形で出す。
/// 時刻は`feed`の`sampleTime`を原点0とするms。
public actor DualLiveRecognizer {
    public enum Mode: Sendable {
        case dual
        case single
    }

    /// 組になるDを待つ間隔の確認。結果が届かない間も、待ちの上限（4秒）を過ぎたものを出すために回す
    static let defaultTickMS = 250

    public nonisolated let inputFormat: AVAudioFormat

    private let speech: any LiveRecognizer
    private var dictation: (any LiveRecognizer)?
    private var state: LiveLayerState
    private var speechJudge = LagJudge()
    private var dictationJudge = LagJudge()
    private let tickMS: Int
    private let nowMS: @Sendable () -> Int64
    private var pendingLogs: [String]
    private var continuation: AsyncStream<LiveLayerOutput>.Continuation?
    private var consumers: [Task<Void, Never>] = []
    private var tickTask: Task<Void, Never>?
    private var fedEndMS: Int64 = 0
    private var levels = ChunkLevels()
    private var closed = false

    /// - Parameter glossary: 認識には渡さない（ja-JPの`contextualStrings`が効かないため）。合成のpromptで使う
    public init(locale: Locale, glossary: Glossary, mode: Mode) async throws {
        let origin = Date(timeIntervalSince1970: 0)
        let speech = try await SystemLiveRecognizer(locale: locale, origin: origin)
        var dictation: SystemLiveRecognizer?
        var logs: [String] = []
        if mode == .dual {
            do {
                let candidate = try await SystemLiveRecognizer(dictationLocale: locale, origin: origin)
                if Self.sameFormat(candidate.inputFormat, speech.inputFormat) {
                    dictation = candidate
                } else {
                    logs.append("DとSで音声の形式が違うため、Sだけで認識する")
                }
            } catch {
                logs.append("Dを始められないため、Sだけで認識する: \(error)")
            }
        }
        self.init(
            speech: speech, dictation: dictation, inputFormat: speech.inputFormat,
            tickMS: Self.defaultTickMS, nowMS: Self.monotonicClock(), initialLogs: logs)
    }

    init(
        speech: any LiveRecognizer,
        dictation: (any LiveRecognizer)?,
        inputFormat: AVAudioFormat,
        tickMS: Int = defaultTickMS,
        nowMS: @escaping @Sendable () -> Int64 = monotonicClock(),
        initialLogs: [String] = []
    ) {
        self.speech = speech
        self.dictation = dictation
        self.inputFormat = inputFormat
        self.tickMS = tickMS
        self.nowMS = nowMS
        self.pendingLogs = initialLogs
        // Dが無ければ組が増えないので、待たずにcandidatesReadyを出す
        self.state = LiveLayerState(primaryWaitMS: dictation == nil ? 0 : 4_000, precise: false)
    }

    /// Sだけで認識している状態か。`.dual`で始めても、Dが使えない・遅れて降格した後は`.single`
    public func activeMode() -> Mode {
        dictation == nil ? .single : .dual
    }

    public func start() async throws -> AsyncStream<LiveLayerOutput> {
        let (stream, continuation) = AsyncStream<LiveLayerOutput>.makeStream()
        self.continuation = continuation
        for line in pendingLogs { continuation.yield(.log(line)) }
        pendingLogs = []

        let speechResults: AsyncStream<TranscriptPiece>
        do {
            speechResults = try await speech.start()
        } catch {
            // Sが始まらなければ何も流れない。まだ始めていないDも含めて後始末し、出力を閉じて投げる
            closed = true
            await dictation?.cancel()
            continuation.finish()
            self.continuation = nil
            throw error
        }
        var dictationResults: AsyncStream<TranscriptPiece>?
        if let dictation {
            do {
                dictationResults = try await dictation.start()
            } catch {
                // Sだけで続ける。半端に始まったDは止めておく
                self.dictation = nil
                await dictation.cancel()
                emit([.log("Dを始められないため、Sだけで認識する: \(error)")])
                emit(state.dictationLost(nowMS: nowMS()))
            }
        }

        consumers.append(
            Task {
                for await piece in speechResults { await self.receiveSpeech(piece) }
                self.speechStreamEnded()
            })
        if let dictationResults {
            consumers.append(
                Task {
                    for await piece in dictationResults { await self.receiveDictation(piece) }
                    await self.dictationStreamEnded()
                })
        }
        let tickMS = self.tickMS
        tickTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(tickMS))
                self.tick()
            }
        }
        return stream
    }

    /// 同じ音声をS・Dへ流す。Dには複製を渡す（bufferは1系統へしか渡せない）。
    /// 呼び出しは逐次にする（前の`feed`が返ってから次を呼ぶ）。`finish()` / `cancel()`の後に来た音声は捨てる
    public func feed(_ buffer: sending AVAudioPCMBuffer, at sampleTime: AVAudioFramePosition) async {
        guard !closed else { return }
        let rate = inputFormat.sampleRate
        let fedStartMS = Int64((Double(sampleTime) / rate * 1000).rounded())
        fedEndMS = Int64((Double(sampleTime + AVAudioFramePosition(buffer.frameLength)) / rate * 1000).rounded())
        // float32 / int16以外は`AudioLevel.dbfs`が-120（無音）を返すので、履歴に入れず「測れない」（暫定文を出す側）にする
        if buffer.frameLength > 0, buffer.floatChannelData != nil || buffer.int16ChannelData != nil {
            levels.append(startMS: fedStartMS, endMS: fedEndMS, dbfs: AudioLevel.dbfs(buffer))
        }
        if let dictation {
            do {
                let copy = try Self.copy(of: buffer)
                await speech.feed(buffer, at: sampleTime)
                await dictation.feed(copy, at: sampleTime)
                return
            } catch {
                emit([.log("Dへ流す音声の複製に失敗した。この小片はSだけへ流す: \(error)")])
            }
        }
        await speech.feed(buffer, at: sampleTime)
    }

    /// 入力を閉じ、残りの待ちを全部出して、出力のstreamを閉じる。各primaryがちょうど1回`candidatesReady`になる。
    /// Sの失敗は投げる。Dの失敗はlogにして、Sの結果を優先する
    public func finish() async throws {
        guard !closed else { return }
        closed = true
        let dictation = self.dictation
        let speech = self.speech
        async let dictationError = Self.failure { try await dictation?.finish() }
        let speechError = await Self.failure { try await speech.finish() }
        if let error = await dictationError {
            emit([.log("Dの終了に失敗した: \(error)")])
        }
        for consumer in consumers { await consumer.value }
        closeOutput()
        if let speechError { throw speechError }
    }

    /// 確定していない発話を待たずに終える。ここまでに出たprimaryの`candidatesReady`は出し切る
    public func cancel() async {
        guard !closed else { return }
        closed = true
        await speech.cancel()
        await dictation?.cancel()
        for consumer in consumers { await consumer.value }
        closeOutput()
    }

    private func closeOutput() {
        tickTask?.cancel()
        tickTask = nil
        emit(state.drain())
        continuation?.finish()
        continuation = nil
    }

    private func receiveSpeech(_ piece: TranscriptPiece) async {
        let now = nowMS()
        emit(state.fast(piece, nowMS: now, levels: levels))
        if speechJudge.observe(fedEndMS: fedEndMS, resultEndMS: piece.endMS, nowMS: now) {
            await degrade(reason: "Sの認識が音声から\(speechJudge.thresholdMS / 1000)秒以上遅れた状態が\(speechJudge.holdMS / 1000)秒続いた")
        }
    }

    private func receiveDictation(_ piece: TranscriptPiece) async {
        guard dictation != nil else { return }
        let now = nowMS()
        emit(state.dictation(piece, nowMS: now, levels: levels))
        if dictationJudge.observe(fedEndMS: fedEndMS, resultEndMS: piece.endMS, nowMS: now) {
            await degrade(reason: "Dの認識が音声から\(dictationJudge.thresholdMS / 1000)秒以上遅れた状態が\(dictationJudge.holdMS / 1000)秒続いた")
        }
    }

    private func tick() {
        emit(state.tick(nowMS: nowMS()))
    }

    /// 結果のstreamが`finish()` / `cancel()`なしに終わった。Sが死んだら認識が止まるので`.error`で知らせる
    private func speechStreamEnded() {
        guard !closed else { return }
        emit([.error("Sの認識が途中で止まった。以降の確定は出ない")])
    }

    /// Dが死んだだけなら、Sだけで続ける
    private func dictationStreamEnded() async {
        guard !closed else { return }
        await degrade(reason: "Dの認識が途中で止まった")
    }

    /// Dを止めて`.single`へ。待っていた組は待たずにSだけで出る
    private func degrade(reason: String) async {
        guard let stopped = dictation, !closed else { return }
        dictation = nil
        emit([.log("\(reason)ため、Dを止めてSだけで認識する")])
        emit(state.dictationLost(nowMS: nowMS()))
        await stopped.cancel()
    }

    private func emit(_ outputs: [LiveLayerOutput]) {
        guard let continuation else { return }
        for output in outputs { continuation.yield(output) }
    }

    private static func failure(_ body: () async throws -> Void) async -> Error? {
        do {
            try await body()
            return nil
        } catch {
            return error
        }
    }

    static func monotonicClock() -> @Sendable () -> Int64 {
        let clock = ContinuousClock()
        let origin = clock.now
        return {
            let parts = (clock.now - origin).components
            return parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000
        }
    }

    private static func sameFormat(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate && a.channelCount == b.channelCount && a.commonFormat == b.commonFormat
            && a.isInterleaved == b.isInterleaved
    }

    /// 元のbufferを一度byte列（Sendable）へ出してから複製へ書く。ポインタで直接つなぐと、
    /// コンパイラが元と複製を同じ領域とみなし、複製をDへ渡せなくなる
    private static func copy(of source: AVAudioPCMBuffer) throws -> sending AVAudioPCMBuffer {
        let format = source.format
        let frames = source.frameLength
        let channels: [[UInt8]] = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: source.audioBufferList)
        ).map { buffer in
            buffer.mData.map { Array(UnsafeRawBufferPointer(start: $0, count: Int(buffer.mDataByteSize))) } ?? []
        }
        guard let target = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw AudioConverterError.bufferAllocationFailed
        }
        target.frameLength = frames
        for (index, bytes) in zip(0..., channels) {
            let destination = UnsafeMutableAudioBufferListPointer(target.mutableAudioBufferList)[index]
            guard let data = destination.mData, !bytes.isEmpty else { continue }
            bytes.withUnsafeBytes { data.copyMemory(from: $0.baseAddress!, byteCount: min(bytes.count, Int(destination.mDataByteSize))) }
        }
        return target
    }
}
