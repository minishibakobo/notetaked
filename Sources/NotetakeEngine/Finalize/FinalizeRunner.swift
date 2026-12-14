import CoreML
import Foundation
import NotetakeCore

public enum FinalizeRunnerError: Error, CustomStringConvertible {
    case noRawAudio(URL)

    public var description: String {
        switch self {
        case .noRawAudio(let directory):
            return "生音声がありません: \(directory.path)"
        }
    }
}

/// 一段目の結果。`result`が`finalize.json`、`candidates`が`<prefix>.candidates.jsonl`になる
public struct FinalizeOutput: Sendable {
    public var result: FinalizeResult
    public var candidates: [CandidatesLine]
}

/// 生音声ディレクトリの全sourceを、2系統の一括認識とオフライン話者分離で確定版の発話にする（一段目。合成はしない）。
/// sourceは並行に処理し、1つのsourceの中でも認識と話者分離を並行に走らせる
public enum FinalizeRunner {
    /// 生音声にmicの入力機器の記録が無い時の入力機器
    private static let unknownInput = InputDevice(name: "不明", uid: "unknown", spatial: false)

    public static func run(
        sessionDirectory: URL, run: Int, speakers: Int?, engines: FinalizeEngines,
        progress: @escaping @Sendable (Source, FinalizeProgress.Stage, Double) -> Void
    ) async throws -> FinalizeOutput {
        let sources = [Source.mic, .system].filter {
            FileManager.default.fileExists(atPath: CaptureSessionPaths.pcmURL(sessionDirectory: sessionDirectory, source: $0).path)
        }
        guard !sources.isEmpty else { throw FinalizeRunnerError.noRawAudio(sessionDirectory) }

        // 2つのsourceを順に処理すると、片方のFluidAudioとSpeechの待ちの間にもう片方が止まる。
        // managerはsourceごとに作るので、並行にしても共有の状態は無い
        let results = try await withThrowingTaskGroup(of: (Int, SourceOutput).self) { group in
            for (index, source) in sources.enumerated() {
                group.addTask {
                    (
                        index,
                        try await runSource(
                            source, sessionDirectory: sessionDirectory, speakers: speakers, engines: engines,
                            progress: progress)
                    )
                }
            }
            var collected: [(Int, SourceOutput)] = []
            for try await item in group { collected.append(item) }
            return collected.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return FinalizeOutput(
            result: FinalizeResult(run: run, sources: results.map(\.result)),
            candidates: results.flatMap(\.candidates))
    }

    private struct SourceOutput: Sendable {
        var result: FinalizeSourceResult
        var candidates: [CandidatesLine]
    }

    private static func runSource(
        _ source: Source, sessionDirectory: URL, speakers: Int?, engines: FinalizeEngines,
        progress: @escaping @Sendable (Source, FinalizeProgress.Stage, Double) -> Void
    ) async throws -> SourceOutput {
        let pcm = try MappedPCMSampleSource(
            url: CaptureSessionPaths.pcmURL(sessionDirectory: sessionDirectory, source: source))
        let timeline = CaptureTimeline(
            lines: try MetaTailReader(url: CaptureSessionPaths.metaURL(sessionDirectory: sessionDirectory, source: source))
                .readNew())
        guard pcm.sampleCount > 0 else {
            return SourceOutput(
                result: FinalizeSourceResult(source: source, utterances: [], speakers: []), candidates: [])
        }

        async let transcribed = engines.transcribe(pcm) { progress(source, .transcribe, $0) }
        async let diarization = engines.diarize(pcm, speakers) { progress(source, .diarize, $0) }
        let (items, diarized) = try await (transcribed, diarization)

        let result = try FinalizeAssembler.sourceResult(
            source: source, phrases: items.map(\.phrase), turns: diarized.turns, centroids: diarized.centroids,
            timeline: timeline, levelDBFS: { AudioLevel.dbfs(pcm.samples(in: $0)) }, fallbackInput: unknownInput)
        let candidates = FinalizeAssembler.candidateLines(
            transcribed: items, turns: diarized.turns, utterances: result.utterances)
        return SourceOutput(result: result, candidates: candidates)
    }
}
