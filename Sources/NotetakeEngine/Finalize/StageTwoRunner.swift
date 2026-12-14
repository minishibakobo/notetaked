import Foundation
import NotetakeCore

/// 収録後の確定の二段目。`candidates.jsonl`の、合成の結果が無い行を合成し、L3の改訂を`timed.jsonl`へ足して
/// `final.md`を書き直す。済んだ行は読み直すだけなので、落ちた後は続きから進む。MacとiPhoneで同じ手順
public enum StageTwoRunner {
    public struct Report: Equatable, Sendable {
        /// 足した改訂の数
        public var revisionCount: Int
        /// 確定済みの最新の回
        public var run: Int?
    }

    /// 仕事が残っていなければ何も呼ばずnilを返す
    /// - Parameter info: `outputDirectory`は、読み物と記録を置くdirectory
    /// - Parameter glossary: 仕事がある時だけ呼ぶ（用語集の読みを、仕事が無い収録で行わないため）
    /// - Parameter started: 合成を始める時。引数は確定済みの最新の回
    /// - Parameter progress: 結果が出た行の割合（0...1）
    public static func run(
        prefix: String, info: CaptureSessionInfo, archive: SessionArchive, fusion: FusionService,
        glossary: @Sendable () -> Glossary, timeout: Duration, started: @Sendable (_ run: Int?) async -> Void,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> Report? {
        let directory = URL(fileURLWithPath: info.outputDirectory)
        let records = try await archive.readRecords(prefix: prefix, in: directory)
        let candidatesURL = SessionFiles.candidatesURL(prefix: prefix, directory: directory)
        let lines = try CandidatesFile.read(from: candidatesURL)
        // modelが無い間は、`.kept(.unavailable)`の行を数えない（あるなら合成し直す）
        let remaining = StageTwoPlan.remaining(
            records: records, lines: lines, retryUnavailable: await fusion.modelAvailable())
        guard !remaining.isEmpty else { return nil }
        let texts = StageTwoPlan.finalTexts(records: records)
        let run = FinalizedRuns.latestRun(in: records, device: info.device)
        await started(run)
        // 合成が不採用なら、一括認識の文の代わりに対応するライブの文をL3の文にする。
        // ライブの文を合成の副候補にも足す案は、tech-termsのL3をライブの水準まで悪化させた（docs/eval/2026-12-14-quality-gaps.md）ので採らない
        let live = StageTwoPlan.liveMatches(records: records).mapValues(\.text)
        let outcomes = try await StageTwoFusion.run(
            candidatesURL: candidatesURL, fusion: fusion, glossary: glossary(),
            only: Set(lines.map(\.utterance).filter { texts[$0] != nil }),
            startTimes: StageTwoPlan.finalStarts(records: records), keptFallbacks: live, timeout: timeout,
            progress: progress)
        // ライブの1文が複数の確定版にまたがる時は、不採用の行だけ、ライブのL1の文を行の境界で切り分けて倒す（行ごとに独立）
        // （切り分けは合成の結果が出揃ってから決まるので、合成の文脈には使わない）
        let slices = StageTwoPlan.liveSlices(
            records: records, eligible: Set(outcomes.filter { $0.value.usesLiveFallback }.keys))
        let revisions = remaining.compactMap { line in
            outcomes[line.utterance]?.revisionRecord(
                segment: line.utterance, l1Text: texts[line.utterance] ?? line.primary.text, layer: .L3,
                liveFallback: live[line.utterance] ?? slices[line.utterance])
        }
        try await archive.applyRevisions(revisions, prefix: prefix, in: directory)
        return Report(revisionCount: revisions.count, run: run)
    }
}
