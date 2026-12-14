@preconcurrency import AVFoundation
import CoreML
import Foundation
import NotetakeCore
import NotetakeEngine

enum DiarizationEval {
    /// 改修前の既定（FluidAudioの既定のoffline）
    static let baseline = DiarizationVariant(kind: .offline, tuning: .fluidAudioDefault)

    /// 現在の既定
    static var current: DiarizationVariant {
        DiarizationVariant(kind: OfflineSpeakerDiarization.defaultKind, tuning: OfflineSpeakerDiarization.defaultTuning(for: OfflineSpeakerDiarization.defaultKind))
    }

    /// 比較用の設定の全部（`notetaked eval --diarize-grid`）
    static let grid: [DiarizationVariant] = [
        "baseline", "baseline:speakers=ref", "offline:threshold=0.4", "offline:threshold=0.8",
        "offline:minSeg=0.5", "offline:minOn=0.3", "offline:minOff=0.3",
        // 旧い既定の距離（0.6）でFaを振る。過統合は直るが、過分割が残る
        "offline:fa=0.1,minSeg=0.5", "offline:fa=0.2,minSeg=0.5", "offline:fa=0.3,minSeg=0.5",
        "offline:fa=0.4,minSeg=0.5", "offline:fa=0.5,minSeg=0.5",
        // 距離を上げて過分割を抑えた上でFaを振る
        "offline:threshold=0.875,fa=0.07,minSeg=0.5", "offline:threshold=0.875,fa=0.1,minSeg=0.5",
        "offline:threshold=0.875,fa=0.2,minSeg=0.5", "default", "offline:threshold=0.875,fa=0.4,minSeg=0.5",
        "offline:threshold=0.875,fa=0.5,minSeg=0.5",
        // 既定の周りの距離
        "offline:threshold=0.8,fa=0.3,minSeg=0.5", "offline:threshold=0.825,fa=0.3,minSeg=0.5",
        "offline:threshold=0.85,fa=0.3,minSeg=0.5", "offline:threshold=0.9,fa=0.3,minSeg=0.5",
        "offline:threshold=0.95,fa=0.3,minSeg=0.5", "offline:threshold=1.0,fa=0.3,minSeg=0.5",
        "default:speakers=ref", "default:speakers=ref,givenThreshold=0.875", "default:minOn=0.3", "default:minOff=0.3",
        "sortformer", "sortformer:minOn=0.3", "sortformer:minOff=0.5", "sortformer:onset=0.3,offset=0.3",
        "sortformer:onset=0.7,offset=0.7",
        "lseend", "lseend:minOn=0.3", "lseend:minOff=0.5", "lseend:onset=0.3,offset=0.3", "lseend:onset=0.7,offset=0.7",
    ].compactMap(DiarizationVariant.init(spec:))

    struct Result: Sendable {
        var score: DiarizationScoring.Score
        var audioSeconds: Double
        /// 方式のmodelの準備を含む、`run`の壁時計
        var elapsedSeconds: Double
        var turns: [SpeakerTurn]
        /// 実時間の何倍で処理したか
        var realtimeFactor: Double { audioSeconds / max(elapsedSeconds, 0.001) }
    }

    /// WAVを16kHz monoのFloat32の生音声（headerなし）へ直して返す。後始末は呼び出し側
    static func writeRawPCM(wav: URL) throws -> (url: URL, seconds: Double) {
        let file = try AVAudioFile(forReading: wav)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { throw CocoaError(.fileReadUnknown) }
        try file.read(into: buffer)
        let converted = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat()).convert(buffer)
        guard let channel = converted.floatChannelData?[0] else { throw CocoaError(.fileReadUnknown) }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diarization-eval-\(UUID().uuidString).f32")
        try CapturePCM.encode(samples).write(to: url)
        return (url, Double(samples.count) / Double(CapturePCM.sampleRate))
    }

    static func evaluate(
        variant: DiarizationVariant, wav: URL, reference: [SpeakerTurn],
        computeUnits: MLComputeUnits = OfflineSpeakerDiarization.defaultComputeUnits
    ) async throws -> Result {
        let (raw, seconds) = try writeRawPCM(wav: wav)
        defer { try? FileManager.default.removeItem(at: raw) }
        let source = try MappedPCMSampleSource(url: raw)
        let clock = ContinuousClock()
        let started = clock.now
        var tuning = variant.tuning
        if variant.floorsWithSortformer {
            let counted = try await sortformerSpeakerCount(source: source, computeUnits: computeUnits)
            tuning.minSpeakers = counted.count
        }
        let output = try await OfflineSpeakerDiarization.run(
            source: source, speakers: variant.givesSpeakerCount ? Set(reference.map(\.speaker)).count : nil,
            kind: variant.kind, tuning: tuning, computeUnits: computeUnits, progress: { _ in })
        let elapsed = (clock.now - started) / .seconds(1)
        return Result(
            score: DiarizationScoring.score(reference: reference, hypothesis: output.turns), audioSeconds: seconds,
            elapsedSeconds: elapsed, turns: output.turns)
    }

    /// Sortformerが数えた話者の人数と、その処理の秒数
    private static func sortformerSpeakerCount(source: MappedPCMSampleSource, computeUnits: MLComputeUnits) async throws
        -> (count: Int, seconds: Double)
    {
        let clock = ContinuousClock()
        let started = clock.now
        let output = try await OfflineSpeakerDiarization.run(
            source: source, speakers: nil, kind: .sortformer, tuning: nil, computeUnits: computeUnits, progress: { _ in })
        return (max(1, Set(output.turns.map(\.speaker)).count), (clock.now - started) / .seconds(1))
    }

    /// 同じWAVを複数の設定で測る。offlineの設定は、推論（`prepare`）を`minSegmentDuration`ごとに1回だけにして、
    /// `cluster`の設定だけ変えて回す（探索が安くなる）。`elapsedSeconds`はmodelの読み込みを含まず、
    /// 共有した推論の秒数をその設定が単独で走った時と同じく全て足した値（`evaluate`の1設定ずつの値と、
    /// modelの読み込み分だけ違う）。offline以外の方式は`run`を1設定ずつ呼ぶ。結果は`variants`と同じ順
    static func evaluateMany(
        variants: [DiarizationVariant], wav: URL, reference: [SpeakerTurn],
        computeUnits: MLComputeUnits = OfflineSpeakerDiarization.defaultComputeUnits,
        onStart: (DiarizationVariant) -> Void = { _ in }
    ) async throws -> [Result] {
        let (raw, seconds) = try writeRawPCM(wav: wav)
        defer { try? FileManager.default.removeItem(at: raw) }
        let source = try MappedPCMSampleSource(url: raw)
        let clock = ContinuousClock()
        let referenceCount = Set(reference.map(\.speaker)).count
        var existingSession: OfflineSpeakerDiarization.OfflineClusteringSession?
        var prepared: [Double: (value: OfflineSpeakerDiarization.OfflineClusteringSession.PreparedOffline?, seconds: Double)] = [:]
        var sortformer: (count: Int, seconds: Double)?
        var results: [Result] = []
        for variant in variants {
            onStart(variant)
            guard variant.kind == .offline else {
                results.append(try await evaluate(variant: variant, wav: wav, reference: reference, computeUnits: computeUnits))
                continue
            }
            let session: OfflineSpeakerDiarization.OfflineClusteringSession
            if let existingSession {
                session = existingSession
            } else {
                session = try await .make(computeUnits: computeUnits)
                existingSession = session
            }
            let key = variant.tuning.minSegmentDuration
            if prepared[key] == nil {
                let preparedAt = clock.now
                let value = try await session.prepare(source: source, tuning: variant.tuning, progress: { _ in })
                prepared[key] = (value, (clock.now - preparedAt) / .seconds(1))
            }
            var tuning = variant.tuning
            var extraSeconds = 0.0
            if variant.floorsWithSortformer {
                if sortformer == nil { sortformer = try await sortformerSpeakerCount(source: source, computeUnits: computeUnits) }
                tuning.minSpeakers = sortformer?.count
                extraSeconds = sortformer?.seconds ?? 0
            }
            let clusteredAt = clock.now
            let output: OfflineSpeakerDiarization.Output
            if let shared = prepared[key]?.value {
                output = try session.cluster(
                    shared, speakers: variant.givesSpeakerCount ? referenceCount : nil, tuning: tuning)
            } else {
                output = OfflineSpeakerDiarization.Output(turns: [], centroids: [:])
            }
            let elapsed = (clock.now - clusteredAt) / .seconds(1) + (prepared[key]?.seconds ?? 0) + extraSeconds
            results.append(
                Result(
                    score: DiarizationScoring.score(reference: reference, hypothesis: output.turns), audioSeconds: seconds,
                    elapsedSeconds: elapsed, turns: output.turns))
        }
        return results
    }
}
