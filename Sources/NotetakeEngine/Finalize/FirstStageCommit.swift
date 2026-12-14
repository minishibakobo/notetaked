import Foundation
import NotetakeCore

/// 一段目の結果（`finalize.json`と`candidates.next.jsonl`）を、確定として取り込む。MacとiPhoneで同じ手順
public enum FirstStageCommit {
    /// 一段目の回。取り込みだけ（認識は済んでいる）なら、結果（`finalize.json`）の回。
    /// そうでなければ、この端末が確定済みの最新の回の次。取り込みだけで結果が無ければ`resultMissing`
    public static func run(
        importOnly: Bool, prefix: String, records: [Record], device: String, resultURL: URL
    ) throws -> Int {
        if importOnly {
            guard let result = try JSONFile.read(FinalizeResult.self, from: resultURL) else {
                throw StandaloneFinalizerError.resultMissing(prefix)
            }
            return result.run
        }
        return (FinalizedRuns.latestRun(in: records, device: device) ?? 0) + 1
    }

    /// 結果の回を確かめ、新しい回の候補で前回の候補を置き換え、取り込み、失敗の回数を消す。
    /// 候補の置き換えは取り込みより前に行う。取り込みの後に落ちると、置き換えが誰にも再開されないため
    /// - Parameter info: `outputDirectory`は、読み物と記録を置くdirectory
    /// - Parameter expectedRun: 結果が持つべき回。合わなければ`StandaloneFinalizerError.resultMismatch`
    public static func commit(
        prefix: String, expectedRun: Int, info: CaptureSessionInfo, sessionDirectory: URL, archive: SessionArchive,
        receivedAt: Int64
    ) async throws -> SessionArchive.ImportOutcome {
        let resultURL = CaptureSessionPaths.finalizeResultURL(sessionDirectory: sessionDirectory)
        let result = try JSONFile.read(FinalizeResult.self, from: resultURL)
        guard let result, result.run == expectedRun else {
            throw StandaloneFinalizerError.resultMismatch(expected: expectedRun, actual: result?.run)
        }
        let outputDirectory = URL(fileURLWithPath: info.outputDirectory)
        try CandidatesFile.promote(
            from: SessionFiles.nextCandidatesURL(prefix: prefix, directory: outputDirectory),
            to: SessionFiles.candidatesURL(prefix: prefix, directory: outputDirectory))
        let outcome = try await archive.importFinalize(
            result: result, info: info, prefix: prefix, receivedAt: receivedAt)
        FinalizeFailurePolicy.succeeded(sessionDirectory: sessionDirectory)
        return outcome
    }
}
