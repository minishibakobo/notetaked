@preconcurrency import AVFoundation
import FluidAudio
import NotetakeCore
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// Engineの話者分離が、iOSシミュレーターでも動き、実用になる速さであることを確かめる。
/// DERの採点やvariantの探索は`notetaked`の評価（`DiarizationEvalTests`）が持つので、ここは評価の型に頼らず、
/// fixtureの正解の人数と、処理の速さだけを見る。話者のmodelは初回に取得するので、取得できない環境ではskipする
final class OfflineSpeakerDiarizationTests: XCTestCase {
    private static let fixtures = [
        "conv-2-alternate", "conv-2-long", "conv-3-backchannel", "conv-4-meeting", "conv-3-holdout", "mono-long", "mono-varied",
    ]

    private func fixtureURL(_ name: String, _ ext: String) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleToken.self)
        #endif
        return try XCTUnwrap(bundle.url(forResource: name, withExtension: ext, subdirectory: "Fixtures/eval"))
    }

    /// WAVを16kHz monoのFloat32の生音声へ直して一時fileに書く。後始末はtestの終わりに行う
    private func writeRawPCM(wav: URL) throws -> (source: MappedPCMSampleSource, seconds: Double) {
        let file = try AVAudioFile(forReading: wav)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let converted = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat()).convert(buffer)
        let channel = try XCTUnwrap(converted.floatChannelData?[0])
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("diarization-\(UUID().uuidString).f32")
        try CapturePCM.encode(samples).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return (try MappedPCMSampleSource(url: url), Double(samples.count) / Double(CapturePCM.sampleRate))
    }

    private struct Run {
        var output: OfflineSpeakerDiarization.Output
        var audioSeconds: Double
        var elapsedSeconds: Double
        var realtimeFactor: Double { audioSeconds / max(elapsedSeconds, 0.001) }
    }

    private func run(_ name: String, speakers: Int? = nil) async throws -> Run {
        let (source, seconds) = try writeRawPCM(wav: try fixtureURL(name, "wav"))
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let output = try await OfflineSpeakerDiarization.run(source: source, speakers: speakers, progress: { _ in })
            return Run(output: output, audioSeconds: seconds, elapsedSeconds: (clock.now - started) / .seconds(1))
        } catch let error as DownloadError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        } catch let error as URLError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        }
    }

    func testDefaultKindIsOfflineAndTuned() {
        XCTAssertEqual(OfflineSpeakerDiarization.defaultKind, .offline)
        XCTAssertEqual(OfflineSpeakerDiarization.defaultTuning(for: .offline), .offlineTuned)
        XCTAssertNotEqual(DiarizerTuning.offlineTuned, .fluidAudioDefault)
    }

    /// 全fixtureの結果を`EVAL`の行に出す（`docs/eval/2026-12-11-after.md`に書く値）。DERはMacの`notetaked eval`が出す
    func testPrintsTheDefaultDiarizationOfEveryFixture() async throws {
        for name in Self.fixtures {
            let result = try await run(name)
            let reference = RTTM.parse(try String(contentsOf: try fixtureURL(name, "rttm"), encoding: .utf8))
            print(
                "EVAL diarize fixture=\(name) "
                    + "speakers=\(Set(result.output.turns.map(\.speaker)).count)/\(Set(reference.map(\.speaker)).count) "
                    + "audio_s=\(String(format: "%.1f", result.audioSeconds)) elapsed_s=\(String(format: "%.2f", result.elapsedSeconds)) "
                    + "x_realtime=\(String(format: "%.1f", result.realtimeFactor))")
            XCTAssertFalse(result.output.turns.isEmpty, name)
        }
    }

    /// 本番の確定処理は`kind` / `tuning`を渡さない。その既定引数が、計測で選んだ調整値になる
    func testRunWithoutKindAndTuningUsesTheTunedDefault() async throws {
        let (source, _) = try writeRawPCM(wav: try fixtureURL("conv-3-backchannel", "wav"))
        let implicit: OfflineSpeakerDiarization.Output
        let explicit: OfflineSpeakerDiarization.Output
        do {
            implicit = try await OfflineSpeakerDiarization.run(source: source, speakers: nil, progress: { _ in })
            explicit = try await OfflineSpeakerDiarization.run(
                source: source, speakers: nil, kind: .offline, tuning: .offlineTuned, progress: { _ in })
        } catch let error as DownloadError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        } catch let error as URLError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        }

        XCTAssertEqual(implicit.turns, explicit.turns)
        XCTAssertEqual(Set(implicit.turns.map(\.speaker)).count, 3)
    }

    /// 収録が長くても実用になる速さ（実時間の10倍以上）で動く。初回のdownloadとCoreMLのコンパイルを計測から外すため、1回流してから測る
    func testDefaultRunsFasterThanRealtime() async throws {
        // 定数にしたisSimulatorでは、後続が「実行されない」警告になりbuild警告ゼロのgateに落ちたので、実行時の環境変数で判定する
        if ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] != nil {
            throw XCTSkip("simulatorのCoreMLはhostのCPUで動き、速さが実機を表さずhostの負荷で上下する。macOSのswift testで確かめる")
        }
        _ = try await run("conv-2-alternate")

        let result = try await run("conv-4-meeting")

        XCTAssertGreaterThan(result.realtimeFactor, 10, "\(result.realtimeFactor)倍")
    }

    /// 推論を共有する`OfflineClusteringSession`（prepare 1回・cluster複数）が、1設定ずつ走らせる`run`と同じ区間を出す。
    /// 探索（`notetaked eval`の既定）が共有経路を使うので、その値が単独で走らせた値と同じであることの根拠
    func testSharedPrepareGivesTheSameTurnsAsRunForEachClusteringSetting() async throws {
        let (source, _) = try writeRawPCM(wav: try fixtureURL("conv-2-alternate", "wav"))
        var looser = DiarizerTuning.offlineTuned
        looser.clusteringThreshold = 0.6
        var given = DiarizerTuning.offlineTuned
        given.clusteringThresholdWithSpeakers = 0.7
        let settings: [(tuning: DiarizerTuning, speakers: Int?)] = [
            (.offlineTuned, nil), (looser, nil), (given, 2),
        ]
        do {
            let session = try await OfflineSpeakerDiarization.OfflineClusteringSession.make()
            let preparedOrNil = try await session.prepare(source: source, tuning: .offlineTuned, progress: { _ in })
            let prepared = try XCTUnwrap(preparedOrNil)
            for setting in settings {
                let isolated = try await OfflineSpeakerDiarization.run(
                    source: source, speakers: setting.speakers, kind: .offline, tuning: setting.tuning, progress: { _ in })
                let shared = try session.cluster(prepared, speakers: setting.speakers, tuning: setting.tuning)

                XCTAssertFalse(isolated.turns.isEmpty)
                XCTAssertEqual(shared.turns, isolated.turns, "threshold=\(setting.tuning.clusteringThreshold) speakers=\(String(describing: setting.speakers))")
                XCTAssertEqual(Set(shared.centroids.keys), Set(isolated.centroids.keys))
            }
        } catch let error as DownloadError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        } catch let error as URLError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        }
    }

    func testSessionRejectsClusteringWithADifferentMinSegmentDurationOrAnInvalidThreshold() async throws {
        let (source, _) = try writeRawPCM(wav: try fixtureURL("conv-2-alternate", "wav"))
        do {
            let session = try await OfflineSpeakerDiarization.OfflineClusteringSession.make()
            let preparedOrNil = try await session.prepare(source: source, tuning: .offlineTuned, progress: { _ in })
            let prepared = try XCTUnwrap(preparedOrNil)

            XCTAssertThrowsError(try session.cluster(prepared, speakers: nil, tuning: .fluidAudioDefault))
            var outOfRange = DiarizerTuning.offlineTuned
            outOfRange.clusteringThreshold = 3
            XCTAssertThrowsError(try session.cluster(prepared, speakers: nil, tuning: outOfRange))
        } catch let error as DownloadError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        } catch let error as URLError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        }
    }

    // MARK: - 調整値の写し方（モデル不要）

    func testDefaultTuningsLeaveTheClusteringConstraintsAtFluidAudioDefaults() {
        for tuning in [DiarizerTuning.offlineTuned, .fluidAudioDefault] {
            let config = OfflineSpeakerDiarization.offlineConfig(tuning: tuning, speakers: nil)

            XCTAssertNil(config.clustering.minSpeakers)
            XCTAssertNil(config.clustering.maxSpeakers)
            XCTAssertNil(config.clustering.numSpeakers)
            XCTAssertEqual(config.clustering.constrainedAssignment, OfflineDiarizerConfig.default.clustering.constrainedAssignment)
        }
    }

    func testConstraintKeysReachTheClusteringConfig() {
        var tuning = DiarizerTuning.offlineTuned
        tuning.minSpeakers = 2
        tuning.maxSpeakers = 4
        tuning.constrainedAssignment = false

        let config = OfflineSpeakerDiarization.offlineConfig(tuning: tuning, speakers: 3)

        XCTAssertEqual(config.clustering.minSpeakers, 2)
        XCTAssertEqual(config.clustering.maxSpeakers, 4)
        XCTAssertEqual(config.clustering.numSpeakers, 3)
        XCTAssertFalse(config.clustering.constrainedAssignment)
        XCTAssertEqual(config.clustering.threshold, tuning.clusteringThresholdWithSpeakers)
    }

    func testMergeJoinsSpeakersWhoseCentroidsAreCloseAndKeepsTheLowerNumber() {
        let output = OfflineSpeakerDiarization.Output(
            turns: [
                SpeakerTurn(speaker: "S1", startMS: 0, endMS: 1000),
                SpeakerTurn(speaker: "S2", startMS: 1000, endMS: 2000),
                SpeakerTurn(speaker: "S3", startMS: 2000, endMS: 3000),
            ],
            centroids: ["S1": [1, 0], "S2": [0, 1], "S3": [0.99, 0.05]])

        let merged = OfflineSpeakerDiarization.merged(output, cosineThreshold: 0.9)

        XCTAssertEqual(merged.turns.map(\.speaker), ["S1", "S2", "S1"])
        XCTAssertEqual(Set(merged.centroids.keys), ["S1", "S2"])
    }

    func testMergeIsTransitiveAndLeavesDistantSpeakersAlone() {
        let output = OfflineSpeakerDiarization.Output(
            turns: ["S1", "S2", "S3", "S4"].enumerated().map {
                SpeakerTurn(speaker: $0.element, startMS: Int64($0.offset) * 1000, endMS: Int64($0.offset + 1) * 1000)
            },
            centroids: ["S1": [1, 0], "S2": [0.9, 0.436], "S3": [0.62, 0.785], "S4": [-1, 0]])

        // S1-S2のcos=0.9、S2-S3のcos=0.9で、S1-S3は0.62なので、閾値0.89ではS1・S2・S3が推移的につながる
        let merged = OfflineSpeakerDiarization.merged(output, cosineThreshold: 0.89)

        XCTAssertEqual(merged.turns.map(\.speaker), ["S1", "S1", "S1", "S4"])
    }
}
