#if canImport(Speech)
import ArgumentParser
@preconcurrency import AVFoundation
import Foundation
import NotetakeCore
import NotetakeEngine
import Speech

@available(macOS 26, iOS 26, *)
enum EvalAudio {
    /// ライブ相当で音声を流す1回の長さ（ms）。実機のマイクの小片に近い値
    static let liveChunkMS = 100

    /// WAVを全部読み、16kHz mono Float32のsampleへ直す
    static func loadSamples(url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else {
            throw ValidationError("failed to allocate read buffer for \(url.lastPathComponent)")
        }
        try file.read(into: buffer)
        let converter = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat())
        let converted = try converter.convert(buffer)
        guard let channel = converted.floatChannelData?[0] else {
            throw ValidationError("no float channel data in \(url.lastPathComponent)")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }

    struct LiveResult {
        /// Sの確定（L1）をつないだ文
        var l1Text: String
        /// 合成（L2）の文。合成できなかった発話はL1の文
        var l2Text: String
        /// 最初の結果（L0。暫定か確定の早い方）が届くまで
        var firstTextMS: Int?
        var finalLagMS: Int?
        var firstFusedMS: Int?
        var fusedLagMS: Int?
        /// 最初の空でない暫定文（L0）が届くまで。確定（L1）が先に届いた時刻は含めない
        var firstVolatileMS: Int?
        /// 空でない暫定文が届いた回数
        var volatileCount: Int
        /// 確定ごとの、音声の先頭からのmsと文。`runBatch`へ渡す
        var utterances: [LiveUtterance]
    }

    /// 音声を流している間にcollectorとfeederが共有する、結果の到着の記録
    private final class Arrivals: @unchecked Sendable {
        private let lock = NSLock()
        private var firstText: ContinuousClock.Instant?
        private var lastPiece: ContinuousClock.Instant?
        private var lastFinal: ContinuousClock.Instant?
        private var firstFused: ContinuousClock.Instant?
        private var lastFused: ContinuousClock.Instant?
        private var firstVolatile: ContinuousClock.Instant?
        private var volatileCount = 0
        /// 確定（L1）の到着順
        private var primaries: [(id: UUID, text: String, startMS: Int, endMS: Int, runs: [TranscriptRun])] = []
        private var readyCount = 0
        private var outcomes: [UUID: FusionOutcome] = [:]

        func recordVolatile(_ text: String, at now: ContinuousClock.Instant) {
            lock.withLock {
                if !text.isEmpty {
                    if firstText == nil { firstText = now }
                    if firstVolatile == nil { firstVolatile = now }
                    volatileCount += 1
                }
                lastPiece = now
            }
        }

        func recordPrimary(id: UUID, candidate: FusionCandidate, runs: [TranscriptRun], at now: ContinuousClock.Instant) {
            lock.withLock {
                if firstText == nil, !candidate.text.isEmpty { firstText = now }
                lastPiece = now
                lastFinal = now
                primaries.append((id, candidate.text, Int(candidate.startMS), Int(candidate.endMS), runs))
            }
        }

        func recordReady() {
            lock.withLock { readyCount += 1 }
        }

        func recordOutcome(id: UUID, _ outcome: FusionOutcome, at now: ContinuousClock.Instant) {
            lock.withLock {
                if firstFused == nil { firstFused = now }
                lastFused = now
                outcomes[id] = outcome
            }
        }

        struct Snapshot {
            var firstText: ContinuousClock.Instant?
            var lastPiece: ContinuousClock.Instant?
            var lastFinal: ContinuousClock.Instant?
            var firstFused: ContinuousClock.Instant?
            var lastFused: ContinuousClock.Instant?
            var firstVolatile: ContinuousClock.Instant?
            var volatileCount: Int
            var utterances: [LiveUtterance]
            var l1Text: String
            var l2Text: String
            /// 確定のうち、合成の入力が出ていない / 合成の結果が届いていない数
            var awaitingReady: Int
            var awaitingOutcome: Int
        }

        func snapshot() -> Snapshot {
            lock.withLock {
                let fused = primaries.map { primary -> String in
                    if case .fused(let text, _)? = outcomes[primary.id] { return text }
                    return primary.text
                }
                let utterances = primaries.map { primary -> LiveUtterance in
                    var l2: String?
                    if case .fused(let text, _)? = outcomes[primary.id] { l2 = text }
                    return LiveUtterance(
                        startMS: primary.startMS, endMS: primary.endMS, l1Text: primary.text, l2Text: l2,
                        runs: primary.runs)
                }
                return Snapshot(
                    firstText: firstText, lastPiece: lastPiece, lastFinal: lastFinal, firstFused: firstFused,
                    lastFused: lastFused, firstVolatile: firstVolatile, volatileCount: volatileCount,
                    utterances: utterances, l1Text: primaries.map(\.text).joined(), l2Text: fused.joined(),
                    awaitingReady: primaries.count - readyCount, awaitingOutcome: readyCount - outcomes.count)
            }
        }
    }

    /// 音声の終わりの後に無音を流して結果を待つ長さの上限（ms）
    static let liveTailLimitMS = 15_000
    /// 合成の結果がまだ残る間に、上限を延ばす長さ（ms）
    static let fusionTailLimitMS = 30_000
    /// 音声の終わり以降に届いた最後の結果から、この間（ms）何も届かなければ待つのをやめる
    static let liveQuietMS = 2_000

    /// 音声を実時間の速さで`DualLiveRecognizer.feed`する。終わった後も実時間で無音を流して結果を待ち、
    /// 待ち終えた時点の記録だけを計測値（CERの文を含む）にする。その後の`finish()`は片付けのためで、
    /// 強制された確定を数えると、発話中の遅れではなく終了処理の時刻が値になってしまうため。
    /// 確定ごとの合成は、serveと同じく`FusionService`へ渡す
    static func runLive(samples: [Float], locale: Locale, glossary: Glossary, model: FusionModel?) async throws
        -> LiveResult
    {
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: glossary, mode: .dual)
        let converter = try AudioConverter(from: PCMBuffer.captureFormat(), to: transcriber.inputFormat)
        let outputs = try await transcriber.start()
        let fusion = FusionService(model: { model })
        let clock = ContinuousClock()
        let started = clock.now
        let arrivals = Arrivals()
        let collector = Task {
            for await output in outputs {
                switch output {
                case .volatile(let text):
                    arrivals.recordVolatile(text, at: clock.now)
                case .primary(let id, let candidate, let runs):
                    arrivals.recordPrimary(id: id, candidate: candidate, runs: runs, at: clock.now)
                case .candidatesReady(let id, let primary, let secondaries):
                    arrivals.recordReady()
                    await fusion.submit(
                        id: id,
                        request: FusionRequest(primary: primary, secondaries: secondaries, glossary: glossary.all),
                        priority: .mic
                    ) { outcome in
                        arrivals.recordOutcome(id: id, outcome, at: clock.now)
                        FileHandle.standardError.write(Data("eval: L2 \(describe(outcome))\n".utf8))
                    }
                case .log(let message):
                    FileHandle.standardError.write(Data("eval: \(message)\n".utf8))
                case .error(let message):
                    FileHandle.standardError.write(Data("eval: error: \(message)\n".utf8))
                }
            }
        }

        let measured: Arrivals.Snapshot
        do {
            let chunkSamples = CapturePCM.sampleRate * liveChunkMS / 1000
            let audioEndMS = samples.count * 1000 / CapturePCM.sampleRate
            let limitMS = audioEndMS + liveTailLimitMS
            let fusionLimitMS = limitMS + fusionTailLimitMS
            var sampleTime: AVAudioFramePosition = 0
            var tick = 0
            while tick * liveChunkMS < fusionLimitMS {
                let from = tick * chunkSamples
                let chunk: [Float] =
                    from < samples.count
                    ? Array(samples[from..<Swift.min(from + chunkSamples, samples.count)])
                    : [Float](repeating: 0, count: chunkSamples)
                let buffer = try PCMBuffer.make(samples: chunk, format: PCMBuffer.captureFormat())
                let converted = try converter.convert(buffer)
                let convertedFrames = converted.frameLength
                await transcriber.feed(converted, at: sampleTime)
                sampleTime += AVAudioFramePosition(convertedFrames)
                tick += 1
                // 実時間の速さを保つため、流し始めからの累積で待つ。小片ごとの待ちを足すと遅れが溜まる
                try await clock.sleep(until: started + .milliseconds(tick * liveChunkMS))

                // 音声の終わり以降に結果が届き、その後しばらく何も届かなければ、待つ必要が無い。
                // 終わり前の結果だけで打ち切ると、結果が束で遅れて届く間に、後ろの確定を取り逃がす。
                // 合成の入力・結果が残る間は、延長した上限まで待つ
                let snapshot = arrivals.snapshot()
                guard let lastPiece = snapshot.lastPiece,
                    milliseconds(of: lastPiece - started) >= audioEndMS,
                    milliseconds(of: clock.now - lastPiece) >= liveQuietMS
                else { continue }
                let fusionPending = snapshot.awaitingReady > 0 || snapshot.awaitingOutcome > 0
                if !fusionPending || tick * liveChunkMS >= fusionLimitMS { break }
            }
            measured = arrivals.snapshot()
            try await transcriber.finish()
            await collector.value
            // 出した合成の結果が全て届くまで待つ（1件ごとにmodelの待ちの上限がある）
            while arrivals.snapshot().awaitingOutcome > 0 { try await Task.sleep(for: .milliseconds(20)) }
        } catch {
            collector.cancel()
            await transcriber.cancel()
            throw error
        }

        let audioEnd = started + .milliseconds(samples.count * 1000 / CapturePCM.sampleRate)
        return LiveResult(
            l1Text: measured.l1Text, l2Text: measured.l2Text,
            firstTextMS: measured.firstText.map { milliseconds(of: $0 - started) },
            finalLagMS: measured.lastFinal.map { milliseconds(of: $0 - audioEnd) },
            firstFusedMS: measured.firstFused.map { milliseconds(of: $0 - started) },
            fusedLagMS: measured.lastFused.map { milliseconds(of: $0 - audioEnd) },
            firstVolatileMS: measured.firstVolatile.map { milliseconds(of: $0 - started) },
            volatileCount: measured.volatileCount, utterances: measured.utterances)
    }

    struct BatchResult {
        /// 2系統の一括認識（合成なし）の文
        var stageOneText: String
        /// 二段目の合成をした文
        var stageTwoText: String
        /// 二段目へライブの結果を反映した文（`LiveAwareStageTwo`。`stageTwoText`の合成結果のうち不採用の発話を、対応するライブの文へ倒す）
        var stageTwoLiveText: String
    }

    /// 生音声の全sampleを2系統で一括認識し（一段目）、確定ごとの合成（二段目）をして、それぞれの文を返す。
    /// 合成は収録後の確定と同じ`StageTwoFusion`。`live`は同じ音声を流した`runLive`の発話ごとの結果
    static func runBatch(
        samples: [Float], locale: Locale, glossary: Glossary, model: FusionModel?, live: [LiveUtterance]
    ) async throws -> BatchResult {
        let rawURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("notetaked-eval-\(UUID().uuidString).f32")
        try CapturePCM.encode(samples).write(to: rawURL)
        let candidatesURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("notetaked-eval-\(UUID().uuidString).candidates.jsonl")
        defer {
            try? FileManager.default.removeItem(at: rawURL)
            try? FileManager.default.removeItem(at: candidatesURL)
        }
        let source = try MappedPCMSampleSource(url: rawURL)
        let items = try await DualBatchRecognizer.transcribe(
            source: source, locale: locale, glossary: glossary, mode: .dual,
            log: { FileHandle.standardError.write(Data("eval: \($0)\n".utf8)) }, progress: { _ in })
        let stageOne = items.map { $0.phrase.runs.map(\.text).joined() }
        let lines = items.map { item in
            CandidatesLine(
                utterance: UUID(), primary: item.candidates[0], secondaries: Array(item.candidates.dropFirst()))
        }
        try CandidatesFile.write(lines, to: candidatesURL)
        // 合成の文脈は、本番の二段目と同じく、不採用の行をライブの文（1対1・多対1の対応）にする
        let spans = items.map {
            StageTwoPlan.Span(start: $0.candidates[0].startMS, end: $0.candidates[0].endMS)
        }
        let fallbacks = Dictionary(
            uniqueKeysWithValues: LiveAwareStageTwo.sentences(spans: spans, live: live).map { (lines[$0.key].utterance, $0.value) })
        let outcomes = try await StageTwoFusion.run(
            candidatesURL: candidatesURL, fusion: FusionService(model: { model }), glossary: glossary,
            keptFallbacks: fallbacks, progress: { _ in })
        for line in lines {
            if let outcome = outcomes[line.utterance] {
                FileHandle.standardError.write(
                    Data("eval: L3 \(describe(outcome)) <- S: \(line.primary.text) / D: \(line.secondaries.map(\.text))\n".utf8))
            }
        }
        func utterances(_ outcomes: [UUID: FusionOutcome]) -> [BatchUtterance] {
            zip(zip(items, lines), stageOne).map { pair, text in
                BatchUtterance(
                    startMS: Int(pair.0.candidates[0].startMS), endMS: Int(pair.0.candidates[0].endMS),
                    stageOneText: text, outcome: outcomes[pair.1.utterance])
            }
        }
        let plain = utterances(outcomes)
        return BatchResult(
            stageOneText: stageOne.joined(), stageTwoText: LiveAwareStageTwo.text(batch: plain, live: []),
            stageTwoLiveText: LiveAwareStageTwo.text(batch: plain, live: live))
    }

    /// 合成の結果を、採否と理由が分かる1行にする（L2 / L3が変わらない時の原因の切り分け用）
    private static func describe(_ outcome: FusionOutcome) -> String {
        switch outcome {
        case .fused(let text, let basis): "fused(\(basis.rawValue)) \(text)"
        case .kept(let reason): "kept(\(reason.recordValue)\(reason.recordDetail.map { ": \($0)" } ?? ""))"
        }
    }

    private static func milliseconds(of duration: Duration) -> Int {
        Int((duration / .milliseconds(1)).rounded())
    }
}
#endif
