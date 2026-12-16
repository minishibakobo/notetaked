#if canImport(Speech)
@preconcurrency import AVFoundation
import Foundation
import NotetakeCore
import NotetakeEngine
import Speech

enum SFOnDeviceError: Error, CustomStringConvertible {
    case notAuthorized(SFSpeechRecognizerAuthorizationStatus)
    case unavailable(Locale)
    case onDeviceUnsupported(Locale)

    var description: String {
        switch self {
        case .notAuthorized(let status):
            "speech recognition is not authorized (status \(status.rawValue))"
        case .unavailable(let locale):
            "SFSpeechRecognizer is unavailable for \(locale.identifier)"
        case .onDeviceUnsupported(let locale):
            "on-device recognition is unsupported for \(locale.identifier)"
        }
    }
}

/// 旧来の`SFSpeechRecognizer`を端末の中だけで動かす、`bench`の第3の認識器。
/// 1回のrequestが約1分で切れるので、こちらから先に区切る。開始から40秒を過ぎて小片が静かな所
/// （無ければ50秒）で旧requestへ`endAudio()`を呼び、次の小片から新しいrequestへ渡す。
/// isFinalを待ってから替える作りにしないのは、通知までに旧requestへ渡した音が失われるため
@available(macOS 26, iOS 26, *)
final class SFOnDeviceRecognizer: BenchRecognizer, @unchecked Sendable {
    static func ensureAuthorized() async throws {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else { throw SFOnDeviceError.notAuthorized(status) }
    }

    private static let softLimitMS: Int64 = 40_000
    private static let hardLimitMS: Int64 = 50_000
    private static let quietDBFS = -45.0

    /// 既存のengineと同じ入力。`AudioConverter`が同形式の変換になり、小片はそのまま`append`される
    let inputFormat = PCMBuffer.captureFormat()

    private let recognizer: SFSpeechRecognizer
    private let origin: Date
    /// 結果の通知を、mainを使わず1本の列で受ける（benchはmainを空けて待つとは限らない）
    private let resultQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// 1つのrequest。結果の時刻に足す、request開始時点の音声上の位置を持つ
    private struct Generation {
        var request: SFSpeechAudioBufferRecognitionRequest
        var task: SFSpeechRecognitionTask?
        var baseMS: Int64
        var startFrames: Int64
        var ended = false
    }

    private let lock = NSLock()
    private var generations: [Int: Generation] = [:]
    private var current = 0
    private var fedFrames: Int64 = 0
    private var finishing = false
    private var resultsLoopError: Error?
    private var piecesContinuation: AsyncStream<TranscriptPiece>.Continuation?
    private var endSignal: AsyncStream<Void>.Continuation?

    init(locale: Locale, origin: Date) throws {
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw SFOnDeviceError.unavailable(locale)
        }
        // サーバーへ落とすと「端末の中だけ」の前提が崩れるので、使えない時は止める
        guard recognizer.supportsOnDeviceRecognition else {
            throw SFOnDeviceError.onDeviceUnsupported(locale)
        }
        recognizer.queue = resultQueue
        self.recognizer = recognizer
        self.origin = origin
    }

    func start() async throws -> AsyncStream<TranscriptPiece> {
        let (stream, continuation) = AsyncStream<TranscriptPiece>.makeStream()
        lock.withLock {
            piecesContinuation = continuation
            beginRequestLocked()
        }
        return stream
    }

    func feed(_ buffer: sending AVAudioPCMBuffer, at sampleTime: AVAudioFramePosition) async {
        let level = AudioLevel.dbfs(buffer)
        lock.withLock {
            if let generation = generations[current] {
                let elapsedMS = (fedFrames - generation.startFrames) * 1000 / Int64(CapturePCM.sampleRate)
                if elapsedMS >= Self.hardLimitMS
                    || (elapsedMS >= Self.softLimitMS && level < Self.quietDBFS)
                {
                    generation.request.endAudio()
                    beginRequestLocked()
                }
            }
            fedFrames += Int64(buffer.frameLength)
            generations[current]?.request.append(buffer)
        }
    }

    func finish() async throws {
        let (signal, signalContinuation) = AsyncStream<Void>.makeStream()
        let waits: Bool = lock.withLock {
            finishing = true
            endSignal = signalContinuation
            guard fedFrames > 0 else { return false }
            generations[current]?.request.endAudio()
            return generations.values.contains { !$0.ended }
        }
        if waits {
            // 打ち切りは`SystemLiveRecognizer.finish()`と同じ5秒
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                signalContinuation.yield()
            }
            var iterator = signal.makeAsyncIterator()
            await iterator.next()
            timeout.cancel()
        }
        let (tasks, pieces, error) = lock.withLock {
            endSignal = nil
            return (generations.values.compactMap(\.task), piecesContinuation, resultsLoopError)
        }
        tasks.forEach { $0.cancel() }
        pieces?.finish()
        if let error { throw error }
    }

    func cancel() async {
        let (generations, pieces) = lock.withLock {
            finishing = true
            return (Array(self.generations.values), piecesContinuation)
        }
        for generation in generations {
            generation.request.endAudio()
            generation.task?.cancel()
        }
        pieces?.finish()
    }

    func resultsError() async -> Error? {
        lock.withLock { resultsLoopError }
    }

    /// `lock`を持って呼ぶ。新しいrequestとtaskを作り、以後の音声をそちらへ渡す。旧requestは渡した分を確定させ続ける
    private func beginRequestLocked() {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true

        let mine = current + 1
        current = mine
        var generation = Generation(
            request: request, task: nil, baseMS: fedFrames * 1000 / Int64(CapturePCM.sampleRate),
            startFrames: fedFrames)
        generation.task = recognizer.recognitionTask(with: request) { [self] result, error in
            handle(result: result, error: error, generation: mine)
        }
        generations[mine] = generation
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?, generation mine: Int) {
        lock.withLock {
            guard let generation = generations[mine], !generation.ended else { return }
            if let result, let piece = makePiece(from: result, baseMS: generation.baseMS) {
                piecesContinuation?.yield(piece)
            }
            guard (result?.isFinal ?? false) || error != nil else { return }
            generations[mine]?.ended = true
            var restart = !finishing && mine == current
            if let error, !Self.isNoSpeech(error) {
                if resultsLoopError == nil { resultsLoopError = error }
                // 音声を渡す前の失敗が続くと新しいrequestを作り続けるので、その時は続けない
                if fedFrames == generation.startFrames { restart = false }
            }
            // 認識器が無音で自分から終えたrequestだけ、ここで替える。こちらが区切った旧requestは替え済み
            if restart { beginRequestLocked() }
            if finishing, !generations.values.contains(where: { !$0.ended }) { endSignal?.yield() }
        }
    }

    /// `lock`を持って呼ぶ
    private func makePiece(from result: SFSpeechRecognitionResult, baseMS: Int64) -> TranscriptPiece? {
        let transcription = result.bestTranscription
        let text = transcription.formattedString
        guard !text.isEmpty else { return nil }
        let originMS = Int64((origin.timeIntervalSince1970 * 1000).rounded())
        let segments = transcription.segments
        let startMS = segments.first.map { Int64(($0.timestamp * 1000).rounded()) } ?? 0
        let endMS = segments.last.map { Int64((($0.timestamp + $0.duration) * 1000).rounded()) } ?? 0
        return TranscriptPiece(
            text: text, startMS: originMS + baseMS + startMS, endMS: originMS + baseMS + endMS,
            confidence: nil, isFinal: result.isFinal)
    }

    /// 無音のrequestが「音声なし」で終わるのは失敗ではない
    private static func isNoSpeech(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1110
    }
}
#endif
