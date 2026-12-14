import CoreML
import FluidAudio
import Foundation
import NotetakeCore

/// 生音声の全体に対する話者分離。話者ごとの区間と、`speakerDatabase`のcentroidを返す
public enum OfflineSpeakerDiarization {
    public struct Output: Sendable {
        public var turns: [SpeakerTurn]
        /// 話者id（`S1`）ごとの声の特徴。offline以外の方式では空
        public var centroids: [String: [Float]]

        public init(turns: [SpeakerTurn], centroids: [String: [Float]]) {
            self.turns = turns
            self.centroids = centroids
        }
    }

    /// 既定は`.cpuAndNeuralEngine`。`.all`と速さが同じでメモリのpeakが小さく、処理後にメモリが戻る。
    /// Macの`.cpuAndGPU`は`invalidConfiguration("Expected 256-dim embeddings, got 512")`で失敗する（spike節6）
    public static let defaultComputeUnits: MLComputeUnits = .cpuAndNeuralEngine

    /// 確定処理の既定の方式
    public static let defaultKind: DiarizerKind = .offline

    /// `kind`の既定の調整値
    public static func defaultTuning(for kind: DiarizerKind) -> DiarizerTuning {
        kind == .offline ? .offlineTuned : .fluidAudioDefault
    }

    /// - `speakers`は話者の人数の目標で、必ずその人数になるとは限らない（`clustering.numSpeakers`）。
    ///   sortformer / lseendは人数を受けない
    /// - `tuning`がnilなら`defaultTuning(for: kind)`
    /// - managerは呼ぶたびに作る（`Sendable`でなく、sourceの並行で共有するとisolationをまたぐため。
    ///   既定の`computeUnits`では共有しても時間とメモリが変わらなかった）
    /// - 話者のmodelは初回だけ取得する。取得できなければthrowする
    /// - 音声に発話が無ければ（`noSpeechDetected`）、区間の無い結果を返す
    public static func run(
        source: MappedPCMSampleSource, speakers: Int?, kind: DiarizerKind = defaultKind, tuning: DiarizerTuning? = nil,
        computeUnits: MLComputeUnits = defaultComputeUnits, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let tuning = tuning ?? defaultTuning(for: kind)
        switch kind {
        case .offline:
            return try await runOffline(
                source: source, speakers: speakers, tuning: tuning, computeUnits: computeUnits, progress: progress)
        case .sortformer:
            return try await runSortformer(source: source, tuning: tuning, computeUnits: computeUnits, progress: progress)
        case .lseend:
            return try await runLSEEND(source: source, tuning: tuning, computeUnits: computeUnits, progress: progress)
        }
    }

    /// 話者分離のmodelを取得して使える形にしておく（取得済みなら読み込むだけ）。音声も文字も送らず、modelだけを
    /// FluidAudioの配布元から取る。取得できなければthrowする（通信できない時に、確定の前に話者分離なしへ切り替える判断に使う）
    public static func ensureModels(computeUnits: MLComputeUnits = defaultComputeUnits) async throws {
        let manager = OfflineDiarizerManager(config: .default)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        try await manager.prepareModels(configuration: configuration)
    }

    /// offlineの設定。`prepare`が見るのは`embedding.minSegmentDurationSeconds`だけで、他は全て`cluster`が見る
    /// （FluidAudio 0.x）。この組み立てを`runOffline`と`OfflineClusteringSession`で共有する
    static func offlineConfig(tuning: DiarizerTuning, speakers: Int?) -> OfflineDiarizerConfig {
        var config = OfflineDiarizerConfig.default
        config.clustering.threshold = speakers == nil ? tuning.clusteringThreshold : tuning.clusteringThresholdWithSpeakers
        config.segmentation.minDurationOn = tuning.minDurationOn
        config.segmentation.minDurationOff = tuning.minDurationOff
        config.embedding.minSegmentDurationSeconds = tuning.minSegmentDuration
        config.clustering.warmStartFa = tuning.vbxFa
        config.clustering.minSpeakers = tuning.minSpeakers
        config.clustering.maxSpeakers = tuning.maxSpeakers
        config.clustering.constrainedAssignment = tuning.constrainedAssignment
        if let speakers {
            config.clustering.numSpeakers = speakers
        }
        return config
    }

    private static func output(of result: DiarizationResult, tuning: DiarizerTuning) -> Output {
        let turns = result.segments.map { segment in
            SpeakerTurn(
                speaker: segment.speakerId, startMS: Int64((Double(segment.startTimeSeconds) * 1000).rounded()),
                endMS: Int64((Double(segment.endTimeSeconds) * 1000).rounded()))
        }
        let output = Output(turns: turns, centroids: result.speakerDatabase ?? [:])
        guard let threshold = tuning.mergeCosineSimilarity else { return output }
        return merged(output, cosineThreshold: threshold)
    }

    /// centroid同士のcos類似度が`cosineThreshold`以上の話者を、番号の小さい方へ併合する（推移的に）。
    /// 併合した後の話者idは連番にしない（`S1`と`S3`が残りうる）。区間は併合しても1つにつながない
    public static func merged(_ output: Output, cosineThreshold: Double) -> Output {
        let ids = output.centroids.keys.sorted { Self.speakerNumber($0) < Self.speakerNumber($1) }
        var parent: [String: String] = Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) })
        func root(_ id: String) -> String {
            var current = id
            while let next = parent[current], next != current { current = next }
            return current
        }
        for (index, first) in ids.enumerated() {
            for second in ids[(index + 1)...] {
                guard let a = output.centroids[first], let b = output.centroids[second],
                    cosineSimilarity(a, b) >= cosineThreshold
                else { continue }
                let (rootA, rootB) = (root(first), root(second))
                guard rootA != rootB else { continue }
                // 番号の小さい方を根にする
                if Self.speakerNumber(rootA) <= Self.speakerNumber(rootB) { parent[rootB] = rootA } else { parent[rootA] = rootB }
            }
        }
        let turns = output.turns.map { turn -> SpeakerTurn in
            guard parent[turn.speaker] != nil else { return turn }
            return SpeakerTurn(speaker: root(turn.speaker), startMS: turn.startMS, endMS: turn.endMS)
        }
        let centroids = output.centroids.filter { root($0.key) == $0.key }
        return Output(turns: turns, centroids: centroids)
    }

    private static func speakerNumber(_ id: String) -> Int {
        Int(id.drop(while: { !$0.isNumber })) ?? Int.max
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return -1 }
        var dot = 0.0, normA = 0.0, normB = 0.0
        for index in a.indices {
            dot += Double(a[index]) * Double(b[index])
            normA += Double(a[index]) * Double(a[index])
            normB += Double(b[index]) * Double(b[index])
        }
        let denominator = (normA * normB).squareRoot()
        return denominator == 0 ? -1 : dot / denominator
    }

    private static func runOffline(
        source: MappedPCMSampleSource, speakers: Int?, tuning: DiarizerTuning, computeUnits: MLComputeUnits,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let manager = OfflineDiarizerManager(config: offlineConfig(tuning: tuning, speakers: speakers))
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        try await manager.prepareModels(configuration: configuration)
        do {
            let result = try await manager.process(audioSource: source, audioLoadingSeconds: 0) { processed, total in
                progress(Double(processed) / Double(max(1, total)))
            }
            return output(of: result, tuning: tuning)
        } catch OfflineDiarizationError.noSpeechDetected {
            return Output(turns: [], centroids: [:])
        }
    }

    /// 推論（`prepare`）を1回にして、`cluster`の設定だけを変えて何度も話者分離する、計測と探索のための口。
    /// 本番の確定は使わず`run`を呼ぶ。`prepare`が見る設定は`DiarizerTuning.minSegmentDuration`だけなので、
    /// 同じ値の設定の間でだけ`PreparedOffline`を共有できる
    public final class OfflineClusteringSession: @unchecked Sendable {
        private let models: OfflineDiarizerModels

        private init(models: OfflineDiarizerModels) {
            self.models = models
        }

        /// modelを1回だけ読み込む。取得できなければthrowする
        public static func make(computeUnits: MLComputeUnits = OfflineSpeakerDiarization.defaultComputeUnits) async throws
            -> OfflineClusteringSession
        {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = computeUnits
            return OfflineClusteringSession(models: try await OfflineDiarizerModels.load(configuration: configuration))
        }

        public struct PreparedOffline: Sendable {
            let value: PreparedDiarization
            public let minSegmentDuration: Double
        }

        /// 音声に発話が無ければnil（`cluster`へ渡さず、区間の無い結果として扱う）
        public func prepare(
            source: MappedPCMSampleSource, tuning: DiarizerTuning, progress: @escaping @Sendable (Double) -> Void
        ) async throws -> PreparedOffline? {
            let manager = OfflineDiarizerManager(config: OfflineSpeakerDiarization.offlineConfig(tuning: tuning, speakers: nil))
            manager.initialize(models: models)
            do {
                let prepared = try await manager.prepare(audioSource: source, audioLoadingSeconds: 0) { processed, total in
                    progress(Double(processed) / Double(max(1, total)))
                }
                return PreparedOffline(value: prepared, minSegmentDuration: tuning.minSegmentDuration)
            } catch OfflineDiarizationError.noSpeechDetected {
                return nil
            }
        }

        /// `prepared`を作った時と`minSegmentDuration`が違う設定は、推論が変わるので受けない
        public func cluster(_ prepared: PreparedOffline, speakers: Int?, tuning: DiarizerTuning) throws -> Output {
            guard prepared.minSegmentDuration == tuning.minSegmentDuration else {
                throw OfflineDiarizationError.invalidConfiguration("minSegmentDurationが違う設定でprepareを共有できない")
            }
            let config = OfflineSpeakerDiarization.offlineConfig(tuning: tuning, speakers: speakers)
            // `prepare`だけが検証を通るので、2つ目以降の設定の不正な値（距離が範囲外など）も、isolatedと同じくここで弾く
            try config.validate()
            let manager = OfflineDiarizerManager(config: config)
            manager.initialize(models: models)
            do {
                return OfflineSpeakerDiarization.output(of: try manager.cluster(prepared.value), tuning: tuning)
            } catch OfflineDiarizationError.noSpeechDetected {
                return Output(turns: [], centroids: [:])
            }
        }
    }

    private static func runSortformer(
        source: MappedPCMSampleSource, tuning: DiarizerTuning, computeUnits: MLComputeUnits,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        let config = SortformerConfig.default
        let models = try await SortformerModels.loadFromHuggingFace(config: config, computeUnits: computeUnits)
        var timelineConfig = DiarizerTimelineConfig.sortformerDefault
        applyTimeline(tuning, to: &timelineConfig)
        let diarizer = SortformerDiarizer(config: config, timelineConfig: timelineConfig)
        diarizer.initialize(models: models)
        return try await Task.detached(priority: .userInitiated) {
            let samples = source.samples(in: 0..<Int64(source.sampleCount))
            let timeline = try diarizer.processComplete(samples, sourceSampleRate: Double(CapturePCM.sampleRate)) { processed, total, _ in
                progress(Double(processed) / Double(max(1, total)))
            }
            return Output(turns: turns(of: timeline), centroids: [:])
        }.value
    }

    private static func runLSEEND(
        source: MappedPCMSampleSource, tuning: DiarizerTuning, computeUnits: MLComputeUnits,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Output {
        var timelineConfig = DiarizerTimelineConfig.default(numSpeakers: 1, frameDurationSeconds: 0.1)
        applyTimeline(tuning, to: &timelineConfig)
        let diarizer = LSEENDDiarizer(timelineConfig: timelineConfig)
        try await diarizer.initialize(variant: .dihard3, computeUnits: computeUnits)
        return try await Task.detached(priority: .userInitiated) {
            let samples = source.samples(in: 0..<Int64(source.sampleCount))
            let timeline = try diarizer.processComplete(samples, sourceSampleRate: Double(CapturePCM.sampleRate)) { processed, total, _ in
                progress(Double(processed) / Double(max(1, total)))
            }
            return Output(turns: turns(of: timeline), centroids: [:])
        }.value
    }

    private static func applyTimeline(_ tuning: DiarizerTuning, to config: inout DiarizerTimelineConfig) {
        config.onsetThreshold = tuning.onsetThreshold
        config.offsetThreshold = tuning.offsetThreshold
        config.minDurationOn = Float(tuning.minDurationOn)
        config.minDurationOff = Float(tuning.minDurationOff)
    }

    /// 話者のslot番号（0始まり）を`S1`...へ。区間は開始時刻順
    private static func turns(of timeline: DiarizerTimeline) -> [SpeakerTurn] {
        var result: [SpeakerTurn] = []
        for (slot, speaker) in timeline.speakers {
            for segment in speaker.finalizedSegments {
                result.append(
                    SpeakerTurn(
                        speaker: "S\(slot + 1)", startMS: Int64((Double(segment.startTime) * 1000).rounded()),
                        endMS: Int64((Double(segment.endTime) * 1000).rounded())))
            }
        }
        return result.sorted { ($0.startMS, $0.speaker) < ($1.startMS, $1.speaker) }
    }
}
