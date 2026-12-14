import AVFoundation
import Foundation
import NotetakeCore

public enum SourceLaneError: Error, Equatable {
    /// 生音声は16kHzで、文字起こしの入力とsample数が一致する前提で時刻を求めている
    case unsupportedSampleRate(Double)
    case notIdle
}

/// 1つのsourceのライブ処理。16kHz monoの音声を`DualLiveRecognizer`へ流し、
/// 出てきた確定・暫定・合成の入力を、時刻を壁時計に直して`Event`で渡す。
/// 収録の記録（`timed.jsonl`）・seq・合成の提出は持たない。それは1収録を束ねる`LiveRecordingSession`の役目で、
/// 1収録に複数のlaneを置ける（lane同士は互いを知らない）。
///
/// 入力は`InputMode`で選ぶ。呼び出し側が`feed`で渡す`.push`（iPhone・Watch。生音声（`.pcm` / `.meta.jsonl`）はこのlaneが書く）と、
/// capture-daemonが書いた生音声のファイルを読む`.tail`（Mac。生音声は書かない）
public actor SourceLane {
    public enum InputMode: Sendable {
        /// 呼び出し側が`feed`で渡す。生音声はこのlaneが書く
        case push
        /// capture-daemonが書く`pcmURL`・`metaURL`を100msごとに読み進める。`startAtEnd`なら、開いた時点のpcmの末尾から読む
        /// （serveが収録を途中から引き継ぐ時）。`feed`・`checkpoint`・`rollback`は使えない
        case tail(pcmURL: URL, metaURL: URL, startAtEnd: Bool)
    }

    public struct Configuration: Sendable {
        public var source: Source
        /// `<source>.pcm`・`<source>.meta.jsonl`を書く先。発話の音量もここから読む
        public var captureDirectory: URL
        /// 収録の始めの入力機器。音声のmetaに入力機器の記録が無い発話の入力機器にもなる
        public var inputDevice: InputDevice
        public var inputMode: InputMode
        /// このlaneの発話の話し手。nilなら収録の`owner`。Macのsystem音声は、利用者本人ではなく相手側（`OwnerLabel.remote`）
        public var owner: String?
        /// 合成の待ち行列での優先度。mic収録は`.mic`、Watch収録やsystem音声は`.watch`
        public var priority: FusionQueuePolicy.Priority
        /// 発話の壁時計の範囲の水平方位（空間収録だけ）。nilなら方位を付けない
        public var direction: (@Sendable (_ startMS: Int64, _ endMS: Int64) async -> Direction?)?

        public init(
            source: Source = .mic, captureDirectory: URL, inputDevice: InputDevice, inputMode: InputMode = .push,
            owner: String? = nil, priority: FusionQueuePolicy.Priority = .mic,
            direction: (@Sendable (_ startMS: Int64, _ endMS: Int64) async -> Direction?)? = nil
        ) {
            self.source = source
            self.captureDirectory = captureDirectory
            self.inputDevice = inputDevice
            self.inputMode = inputMode
            self.owner = owner
            self.priority = priority
            self.direction = direction
        }
    }

    /// Sの確定（L1）の候補。時刻は壁時計。収録の記録へ書くかは`LiveRecordingSession`が決める
    public struct Piece: Sendable, Equatable {
        /// 確定のsegのidと、後から届く合成の入力・結果の発話idを兼ねる
        public var id: UUID
        public var text: String
        public var startMS: Int64
        public var endMS: Int64
        public var confidence: Double?
        public var levelDBFS: Double
        public var input: InputDevice
        public var direction: Direction?
        /// 文のrun単位の時間範囲（壁時計）。1つでも壁時計へ直せないrunがあれば空（一部だけでは切り分けを誤らせる）
        public var runs: [TranscriptRun] = []
    }

    public enum Event: Sendable {
        /// L0（暫定）
        case volatile(String)
        /// Sの確定（L1）の候補
        case l1(Piece)
        /// 合成（L2）の入力の組。`l1`で出した発話と同じid。候補の時刻は壁時計のms
        case candidatesReady(id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate])
        case log(String)
        case failure(LiveFailure)
        /// 失敗していた操作が戻った
        case recovered(LiveOperation)
    }

    private static let pollInterval: Duration = .milliseconds(100)

    private enum Phase {
        case idle
        case opened
        case running
        case stopping
        case closed
    }

    public nonisolated let source: Source
    public nonisolated let priority: FusionQueuePolicy.Priority
    public nonisolated let owner: String?

    private let configuration: Configuration
    private let transcriber: DualLiveRecognizer
    private let converter: AudioConverter

    private var phase = Phase.idle
    private var emit: @Sendable (Event) -> Void = { _ in }
    private var writer: RawAudioWriter?
    /// `.tail`の読み手。書き手が別のprocessなので、読むのはこのlaneだけ
    private var tailPCM: PCMTailReader?
    private var tailMeta: MetaTailReader?
    private var pollTask: Task<Void, Never>?
    /// `.tail`で文字起こしへ渡したsample数。文字起こしの時刻の原点（0）は、最初に渡したsampleの番号（`locator.firstSample`）
    private var fedFrames: AVAudioFramePosition = 0
    /// 発話の音量を読む生音声
    private var pcmURL: URL
    private var locator = LivePieceLocator(firstSample: 0)
    /// `l1`を出した発話の壁時計の範囲。合成の入力の主候補の時刻にする（出せなかった発話の入力は捨てる）
    private var located: [UUID: LivePieceLocator.Location] = [:]
    private var forwardTask: Task<Void, Never>?
    private var isFeeding = false
    /// 文字起こしへ渡したsample番号の端。生音声を`rollback`で戻して同じ範囲を書き直しても、
    /// 文字起こしへは二度渡さない（同じ範囲の重複で、同じ発話が二重に出ないように）
    private var transcribedUpTo: Int64 = 0
    private var lastReported: String?
    /// 生音声を書けない状態が続いている。書けたら戻し、次の失敗でまた伝える
    private var writeFailing = false
    /// テストが生音声の書き込みの失敗を起こすための差し込み口。書き込みの直前に呼び、投げたら書けなかった扱いにする
    var writeFault: (@Sendable () throws -> Void)?
    /// 同じく、書き直す位置へ戻す操作の失敗を起こす
    var rollbackFault: (@Sendable () throws -> Void)?

    func setWriteFault(_ fault: (@Sendable () throws -> Void)?) {
        writeFault = fault
    }

    func setRollbackFault(_ fault: (@Sendable () throws -> Void)?) {
        rollbackFault = fault
    }

    public init(configuration: Configuration, transcriber: DualLiveRecognizer) throws {
        let inputFormat = transcriber.inputFormat
        guard inputFormat.sampleRate == Double(CapturePCM.sampleRate) else {
            throw SourceLaneError.unsupportedSampleRate(inputFormat.sampleRate)
        }
        self.configuration = configuration
        self.source = configuration.source
        self.priority = configuration.priority
        self.owner = configuration.owner
        self.transcriber = transcriber
        pcmURL = CaptureSessionPaths.pcmURL(sessionDirectory: configuration.captureDirectory, source: configuration.source)
        converter = try AudioConverter(from: PCMBuffer.captureFormat(), to: inputFormat)
    }

    /// 入力の用意（`.push`は生音声を開く、`.tail`は読み手を作る）。
    /// `LiveRecordingSession`が収録の記録を書いた後、文字起こしを始める前に呼ぶ
    public func open() throws {
        guard phase == .idle else { throw SourceLaneError.notIdle }
        switch configuration.inputMode {
        case .push:
            let writer = try RawAudioWriter(directory: configuration.captureDirectory, source: source)
            writer.noteDevice(configuration.inputDevice)
            self.writer = writer
        case .tail(let pcmURL, let metaURL, let startAtEnd):
            let firstSample = startAtEnd ? PCMTailReader.sampleCount(of: pcmURL) : 0
            self.pcmURL = pcmURL
            tailPCM = PCMTailReader(url: pcmURL, startSample: firstSample)
            tailMeta = MetaTailReader(url: metaURL)
            locator = LivePieceLocator(firstSample: firstSample)
        }
        phase = .opened
    }

    /// 文字起こしを始める。以後の出来事は`emit`へ、出た順に同期で渡す
    public func start(emit: @escaping @Sendable (Event) -> Void) async throws {
        guard phase == .opened else { throw SourceLaneError.notIdle }
        self.emit = emit
        let outputs = try await transcriber.start()
        phase = .running
        forwardTask = Task {
            for await output in outputs { await self.accept(output) }
        }
        if tailPCM != nil {
            pollTask = Task {
                while !Task.isCancelled {
                    await self.pollOnce()
                    try? await Task.sleep(for: Self.pollInterval)
                }
            }
        }
    }

    /// 16kHz monoのsampleを、生音声へ書き、文字起こしへ流す。`bufferStartMS`はその音声の先頭の壁時計（epoch ms）。
    /// 生音声の先頭sampleの番号を返す。書けなかった音声は文字起こしへも流さず（番号を生音声と揃えるため）、nilを返す。
    /// 呼び出しは逐次にする
    @discardableResult
    public func feed(samples: [Float], bufferStartMS: Int64) async -> Int64? {
        guard phase == .running, let writer, !samples.isEmpty else { return nil }
        isFeeding = true
        defer { isFeeding = false }
        let first: Int64
        do {
            try writeFault?()
            first = try writer.write(samples: samples, bufferStartMS: bufferStartMS)
            if writeFailing {
                writeFailing = false
                emit(.recovered(.rawAudio(source)))
            }
        } catch {
            // 書けなかった音声は文字起こしへも流さないので、収録が実質止まる。失敗が始まった時に1度だけ利用者へ伝える
            if !writeFailing {
                writeFailing = true
                emit(.failure(LiveFailure(operation: .rawAudio(source), message: "生音声を書けません。収録が止まっています: \(error)")))
            }
            return nil
        }
        // 書き直した範囲は渡し済みなので、まだ渡していない先の分だけを渡す
        let skip = Int(max(0, min(Int64(samples.count), transcribedUpTo - first)))
        transcribedUpTo = max(transcribedUpTo, first + Int64(samples.count))
        guard skip < samples.count else { return first }
        do {
            let fresh = skip == 0 ? samples : Array(samples[skip...])
            let converted = try converter.convert(try PCMBuffer.make(samples: fresh, format: PCMBuffer.captureFormat()))
            await transcriber.feed(converted, at: first + Int64(skip))
        } catch {
            report("文字起こしへ音声を渡せません: \(error)")
        }
        return first
    }

    /// 生音声の今の位置。まとまり（Watchの小片など）を書く前に控える。書き手が無ければnil
    public func checkpoint() -> RawAudioCheckpoint? {
        try? writer?.checkpoint()
    }

    /// `checkpoint`より後に書いた生音声を捨てて戻す（まとまりの途中で失敗した時、書き手が落ちて開き直した時）。
    /// 失敗は伝える（戻せないと、続きの音声が二重になる）
    public func rollback(to checkpoint: RawAudioCheckpoint) {
        guard let writer else { return }
        do {
            try rollbackFault?()
            try writer.rollback(to: checkpoint)
        } catch {
            // 戻せないままの続きの書き込みが成功した時に、`recovered`を伝えられるようにする
            writeFailing = true
            emit(.failure(LiveFailure(operation: .rawAudio(source), message: "生音声を書き直す位置へ戻せません: \(error)")))
        }
    }

    /// 入力機器の変更。次に書く音声から、生音声のmetaへdevice行を足し、以後の発話の入力機器にする
    public func noteInput(_ device: InputDevice) {
        writer?.noteDevice(device)
    }

    /// 生音声のmetaへ方位の行を足す。`sample`は`feed`が返した番号から数える
    public func noteDirection(sample: Int64, endSample: Int64, direction: Direction) {
        guard phase == .running, let writer else { return }
        do {
            try writer.appendDirection(sample: sample, endSample: endSample, direction: direction)
        } catch {
            report("方位を書けません: \(error)")
        }
    }

    /// 文字起こしの残りを出し切り、生音声を閉じる。出し切った分の`Event`は、戻る前に全て渡し終える
    public func stop() async {
        guard phase == .running else { return }
        phase = .stopping
        // 流している最中の音声を、finishの前に流し終える
        while isFeeding { try? await Task.sleep(for: .milliseconds(5)) }
        if pollTask != nil {
            await stopPolling()
            // 読む繰り返しを止めるまでにcapture-daemonが書いた分も、finishの前に流す
            await pollOnce()
        }
        do {
            try await transcriber.finish()
        } catch {
            emit(.log("文字起こしの終了で失敗しました: \(error)"))
            await transcriber.cancel()
        }
        await forwardTask?.value
        forwardTask = nil
        closeWriter()
        phase = .closed
    }

    /// 出し切らずに打ち切る（アプリの終了、始めるのに失敗した収録の後始末）。始めていなくても呼べる
    public func abort() async {
        switch phase {
        case .idle, .closed:
            return
        case .opened:
            break
        case .running, .stopping:
            await stopPolling()
            await transcriber.cancel()
            await forwardTask?.value
            forwardTask = nil
        }
        closeWriter()
        phase = .closed
    }

    private func closeWriter() {
        writer?.close()
        writer = nil
        tailPCM = nil
        tailMeta = nil
    }

    private func stopPolling() async {
        pollTask?.cancel()
        await pollTask?.value
        pollTask = nil
    }

    // MARK: - `.tail`の入力

    /// 生音声の新しいsampleを文字起こしへ渡し、時刻の記録（anchor・device）を`locator`へ足す
    private func pollOnce() async {
        guard let tailPCM, let tailMeta else { return }
        let samples: [Float]
        do {
            samples = try tailPCM.readNew()
        } catch {
            report("ライブの文字起こしで生音声を読めません: \(error)")
            return
        }
        // 書き手（capture-daemon）はsampleを書いてから、そのanchorを書く。sampleを読んだ後にmetaを読むので、
        // 読んだ最新のsampleのanchorは、次の読みまで揃わないことがある。発話の確定は認識の遅れの後に出るので、
        // 通常は間に合う（間に合わなければ、基準点が無い発話としてlogで落とす）。
        // metaを読めなくても、読んだsampleは文字起こしへ渡す
        do {
            for line in try tailMeta.readNew() {
                locator.timeline.apply(line)
            }
        } catch {
            report("ライブの文字起こしで時刻の記録を読めません: \(error)")
        }
        guard !samples.isEmpty else { return }
        do {
            let converted = try converter.convert(try PCMBuffer.make(samples: samples, format: PCMBuffer.captureFormat()))
            let frames = AVAudioFramePosition(converted.frameLength)
            await transcriber.feed(converted, at: fedFrames)
            fedFrames += frames
        } catch {
            // 渡せなかった分も数え、以後の発話の時刻とsampleの対応を保つ（入力は生音声と同じsample rate）
            fedFrames += AVAudioFramePosition(samples.count)
            report("ライブの文字起こしへ生音声を渡せません: \(error)")
        }
    }

    // MARK: - 文字起こしの出力

    private func accept(_ output: LiveLayerOutput) async {
        switch output {
        case .volatile(let text):
            emit(.volatile(text))
        case .primary(let id, let candidate, let runs):
            await acceptPrimary(id: id, candidate: candidate, runs: runs)
        case .candidatesReady(let id, let primary, let secondaries):
            // 確定を出せなかった発話は、合成しても書き込み先が無い
            guard let location = located.removeValue(forKey: id) else { return }
            var wallPrimary = primary
            wallPrimary.startMS = location.startMS
            wallPrimary.endMS = location.endMS
            emit(.candidatesReady(id: id, primary: wallPrimary, secondaries: secondaries.map(wallClock)))
        case .log(let message):
            emit(.log(message))
        case .error(let message):
            emit(
                .failure(
                    LiveFailure(
                        operation: .transcription(source),
                        message: "\(source.rawValue)のライブの文字起こしが止まりました: \(message)")))
        }
    }

    private func acceptPrimary(id: UUID, candidate: FusionCandidate, runs: [TranscriptRun]) async {
        guard !candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // `.push`の時刻対応は書き手が持つ。`.tail`は`pollOnce`が足している
        if let writer { locator.timeline = writer.timeline }
        guard let location = locator.locate(startMS: candidate.startMS, endMS: candidate.endMS) else {
            // 本文は端末の外へ出るlog（診断の取り出し）に残さない
            report("時刻の基準点が無いため発話を出せません（\(candidate.text.count)文字、\(candidate.startMS)〜\(candidate.endMS)ms）")
            return
        }
        located[id] = location
        let level: Double
        do {
            level = AudioLevel.dbfs(try PCMTailReader.samples(in: location.samples, of: pcmURL))
        } catch {
            report("発話の音量を読めません: \(error)")
            level = -120
        }
        let direction = await configuration.direction?(location.startMS, location.endMS)
        emit(
            .l1(
                Piece(
                    id: id, text: candidate.text, startMS: location.startMS, endMS: location.endMS,
                    confidence: candidate.confidence, levelDBFS: level,
                    input: location.input ?? configuration.inputDevice, direction: direction,
                    runs: wallClock(runs))))
    }

    /// segと同じ`locator`で、runの時刻を壁時計へ直す
    private func wallClock(_ runs: [TranscriptRun]) -> [TranscriptRun] {
        let moved = runs.compactMap { run -> TranscriptRun? in
            guard let location = locator.locate(startMS: run.startMS, endMS: run.endMS) else { return nil }
            return TranscriptRun(text: run.text, startMS: location.startMS, endMS: location.endMS)
        }
        return moved.count == runs.count ? moved : []
    }

    /// 基準点が無ければ、feed開始からのmsのまま渡す（合成の文脈の並びが崩れるだけで、文は変わらない）
    private func wallClock(_ candidate: FusionCandidate) -> FusionCandidate {
        guard let location = locator.locate(startMS: candidate.startMS, endMS: candidate.endMS) else { return candidate }
        var moved = candidate
        moved.startMS = location.startMS
        moved.endMS = location.endMS
        return moved
    }

    /// 同じ失敗が続く間は1度だけ伝える
    private func report(_ message: String) {
        guard message != lastReported else { return }
        lastReported = message
        emit(.log(message))
    }
}
