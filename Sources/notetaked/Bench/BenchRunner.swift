#if canImport(Speech)
@preconcurrency import AVFoundation
import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine
import Speech

/// 同じ音声を、複数の認識器へ同じ時刻に渡して、結果の到着を記録する
@available(macOS 26, iOS 26, *)
enum BenchRunner {
    /// 流し始め（`ContinuousClock`）からの経過msで、到着を溜める
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var rows: [BenchRow] = []
        private var finishing = false
        private var lastResultMS: Int?
        private let forcedAfterFinish: Bool

        init(forcedAfterFinish: Bool) {
            self.forcedAfterFinish = forcedAfterFinish
        }

        func record(_ piece: TranscriptPiece, receivedMS: Int) {
            lock.withLock {
                let kind: BenchKind =
                    !piece.isFinal ? .volatile : (finishing && forcedAfterFinish ? .forced : .final)
                rows.append(
                    BenchRow(
                        kind: kind, receivedMS: receivedMS, startMS: Int(piece.startMS),
                        endMS: Int(piece.endMS), text: piece.text))
                if kind != .forced { lastResultMS = receivedMS }
            }
        }

        func beginFinishing() { lock.withLock { finishing = true } }
        var last: Int? { lock.withLock { lastResultMS } }
        var snapshot: [BenchRow] { lock.withLock { rows } }
    }

    private struct Lane {
        let name: BenchEngineName
        let recognizer: any BenchRecognizer
        let converter: AudioConverter
        let recorder: Recorder
        var collector: Task<Void, Never>?
        var sampleTime: AVAudioFramePosition = 0
    }

    private static let chunkMS = 100

    static func run(
        samples: [Float], engines: [BenchEngineName], locale: Locale, realtime: Bool, outDir: URL
    ) async throws {
        try await ensureAssets(engines: engines, locale: locale)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        // 結果のstartMS / endMSを音声の先頭からのmsにするため、originはepochの0にする
        let origin = Date(timeIntervalSince1970: 0)
        var lanes: [Lane] = []
        for name in engines {
            let recognizer = try await makeRecognizer(name, locale: locale, origin: origin)
            let converter = try AudioConverter(from: PCMBuffer.captureFormat(), to: recognizer.inputFormat)
            FileHandle.standardError.write(
                Data("bench: \(name.rawValue) inputFormat=\(recognizer.inputFormat)\n".utf8))
            lanes.append(
                Lane(
                    name: name, recognizer: recognizer, converter: converter,
                    recorder: Recorder(forcedAfterFinish: realtime)))
        }

        let clock = ContinuousClock()
        // 全engineのstartを済ませてから時計を始める。起動の時間を遅れに混ぜない
        var streams: [AsyncStream<TranscriptPiece>] = []
        for lane in lanes { streams.append(try await lane.recognizer.start()) }
        let started = clock.now
        for index in lanes.indices {
            let recorder = lanes[index].recorder
            let stream = streams[index]
            lanes[index].collector = Task {
                for await piece in stream {
                    recorder.record(piece, receivedMS: milliseconds(of: clock.now - started))
                }
            }
        }

        let audioEndMS = samples.count * 1000 / CapturePCM.sampleRate
        let policy = BenchStopPolicy(audioEndMS: audioEndMS)
        let chunkSamples = CapturePCM.sampleRate * chunkMS / 1000
        var tick = 0
        do {
            while true {
                if realtime {
                    // その100msが経過してからでないと渡せない。累積で待ち、小片ごとの待ちの誤差を溜めない
                    try await clock.sleep(until: started + .milliseconds((tick + 1) * chunkMS))
                } else if tick * chunkSamples >= samples.count {
                    break
                }
                let from = tick * chunkSamples
                let chunk: [Float] =
                    from < samples.count
                    ? Array(samples[from..<Swift.min(from + chunkSamples, samples.count)])
                    : [Float](repeating: 0, count: chunkSamples)
                let buffer = try PCMBuffer.make(samples: chunk, format: PCMBuffer.captureFormat())
                for index in lanes.indices {
                    let converted = try lanes[index].converter.convert(buffer)
                    let frames = converted.frameLength
                    await lanes[index].recognizer.feed(converted, at: lanes[index].sampleTime)
                    lanes[index].sampleTime += AVAudioFramePosition(frames)
                }
                tick += 1
                if realtime {
                    let elapsed = milliseconds(of: clock.now - started)
                    if lanes.allSatisfy({ policy.shouldStop(elapsedMS: elapsed, lastResultMS: $0.recorder.last) }) {
                        break
                    }
                }
            }
            // laneごとに並行して閉じ、forcedの印もそのlaneの`finish()`の直前に立てる。
            // 順に閉じると、先のlaneの待ち（最大5秒）の間に後のlaneへ自然に届いた確定がforcedになる
            await withTaskGroup(of: Void.self) { group in
                for lane in lanes {
                    let recognizer = lane.recognizer
                    let recorder = lane.recorder
                    let name = lane.name.rawValue
                    group.addTask {
                        recorder.beginFinishing()
                        do {
                            try await recognizer.finish()
                        } catch {
                            FileHandle.standardError.write(Data("bench: \(name) finish failed: \(error)\n".utf8))
                        }
                    }
                }
            }
            for lane in lanes {
                await lane.collector?.value
                if let error = await lane.recognizer.resultsError() {
                    FileHandle.standardError.write(
                        Data("bench: \(lane.name.rawValue) results failed: \(error)\n".utf8))
                }
            }
        } catch {
            for lane in lanes {
                lane.collector?.cancel()
                await lane.recognizer.cancel()
            }
            throw error
        }

        for lane in lanes {
            let rows = lane.recorder.snapshot
            let url = outDir.appendingPathComponent("\(lane.name.rawValue).tsv")
            try BenchRow.fileText(rows, fastFeed: !realtime).write(to: url, atomically: true, encoding: .utf8)
            print(BenchSummary(rows: rows, audioEndMS: audioEndMS).line(engine: lane.name.rawValue))
        }
    }

    private static func ensureAssets(engines: [BenchEngineName], locale: Locale) async throws {
        if engines.contains(where: { $0 != .dictation && $0 != .sfOnDevice }) {
            try await SystemLiveRecognizer.ensureAssets(locale: locale)
        }
        if engines.contains(.dictation) {
            try await SystemLiveRecognizer.ensureDictationAssets(locale: locale)
        }
        // modelは取得せず、許可だけを求める。許可が無ければ他のengineを動かす前に止める
        if engines.contains(.sfOnDevice) {
            try await SFOnDeviceRecognizer.ensureAuthorized()
        }
    }

    private static func makeRecognizer(
        _ name: BenchEngineName, locale: Locale, origin: Date
    ) async throws -> any BenchRecognizer {
        switch name {
        case .sFast:
            try await SystemLiveRecognizer(locale: locale, origin: origin)
        case .sPrecise:
            try await SystemLiveRecognizer(locale: locale, origin: origin, reportingOptions: [.volatileResults])
        case .sBatch:
            try await SystemLiveRecognizer(locale: locale, origin: origin, reportingOptions: [])
        case .dictation:
            try await SystemLiveRecognizer(dictationLocale: locale, origin: origin)
        case .sfOnDevice:
            try SFOnDeviceRecognizer(locale: locale, origin: origin)
        }
    }

    private static func milliseconds(of duration: Duration) -> Int {
        Int((duration / .milliseconds(1)).rounded())
    }
}
#endif
