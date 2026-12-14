import Foundation

public enum FinalizeRecovery {
    /// 収録中でなく、まだ確定していない収録を、古い順に返す。
    /// 自動の再試行を使い切った収録と、`session.json`や`timed.jsonl`の無い収録は入れない。
    /// 結果ファイルの回が確定済みの回より新しければ、確定し直さずに取り込む
    public static func actions(
        facts: [RawSessionFacts], recordingPrefix: String?, modelAvailable: Bool = false
    ) -> [RecoveryAction] {
        var actions: [RecoveryAction] = []
        for fact in facts.sorted(by: { $0.prefix < $1.prefix }) {
            guard fact.prefix != recordingPrefix, fact.hasSessionInfo, fact.timedExists else { continue }
            if let resultRun = fact.resultRun, resultRun > (fact.latestFinalizedRun ?? 0) {
                actions.append(.importResult(prefix: fact.prefix, run: resultRun))
            } else if fact.latestFinalizedRun != nil {
                // 二段目は終わりに`final.md`を書き直すので、`render`は要らない
                if fact.fusionPending || (modelAvailable && fact.fusionRetryable) {
                    actions.append(.fuse(prefix: fact.prefix))
                } else if fact.finalIsStale {
                    actions.append(.render(prefix: fact.prefix))
                }
            } else if !FinalizeRetryPolicy.isGivenUp(failureCount: fact.failureCount) {
                actions.append(.finalize(prefix: fact.prefix))
            }
        }
        return actions
    }

    /// 起動時に`gaveUp`として伝える収録。確定済みでなく、自動の再試行を使い切っている
    public static func gaveUp(facts: [RawSessionFacts], recordingPrefix: String?) -> [String] {
        facts.sorted(by: { $0.prefix < $1.prefix }).filter { fact in
            fact.prefix != recordingPrefix && fact.hasSessionInfo && fact.timedExists
                && fact.latestFinalizedRun == nil && (fact.resultRun ?? 0) == 0
                && FinalizeRetryPolicy.isGivenUp(failureCount: fact.failureCount)
        }.map(\.prefix)
    }

    /// `rawBase`（`notetake-capture`の親）の下の生音声ディレクトリを調べる。読めなかったものは事実に反映し、
    /// `errors`へ理由を返す
    public static func scan(
        rawBase: URL = URL(fileURLWithPath: NSTemporaryDirectory())
    ) -> (facts: [RawSessionFacts], errors: [String]) {
        scan(captureRoot: rawBase.appendingPathComponent("notetake-capture"))
    }

    /// 生音声ディレクトリの親（`<captureRoot>/<prefix>/`）を直接指す版。iPhoneは生音声を`Application Support`に置くため、
    /// 一時ディレクトリ配下の`notetake-capture`とは場所が違う。
    /// - Parameter outputDirectory: 指定すれば、`session.json`の出力先でなくこちらを読む（iPhoneはappのcontainerのpathが
    ///   変わりうるため、書いた時の絶対pathを信じない）
    public static func scan(
        captureRoot root: URL, outputDirectory fixedOutputDirectory: URL? = nil
    ) -> (facts: [RawSessionFacts], errors: [String]) {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var facts: [RawSessionFacts] = []
        var errors: [String] = []
        for prefix in entries.sorted() {
            let directory = root.appendingPathComponent(prefix)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
            else { continue }
            var fact = RawSessionFacts(prefix: prefix, hasSessionInfo: false, timedExists: false)
            do {
                guard
                    let info = try JSONFile.read(
                        CaptureSessionInfo.self, from: CaptureSessionPaths.sessionInfoURL(sessionDirectory: directory))
                else {
                    facts.append(fact)
                    continue
                }
                fact.hasSessionInfo = true
                let outputDirectory = fixedOutputDirectory ?? URL(fileURLWithPath: info.outputDirectory)
                let timedURL = SessionFiles.timedURL(prefix: prefix, directory: outputDirectory)
                if FileManager.default.fileExists(atPath: timedURL.path) {
                    fact.timedExists = true
                    let records = NDJSON.decodeAll(String(decoding: try Data(contentsOf: timedURL), as: UTF8.self))
                    fact.latestFinalizedRun = FinalizedRuns.latestRun(in: records, device: info.device)
                    let lines = try CandidatesFile.read(
                        from: SessionFiles.candidatesURL(prefix: prefix, directory: outputDirectory))
                    fact.fusionPending = !StageTwoPlan.remaining(records: records, lines: lines).isEmpty
                    fact.fusionRetryable =
                        !StageTwoPlan.remaining(records: records, lines: lines, retryUnavailable: true).isEmpty
                    fact.finalIsStale = isStale(
                        final: SessionFiles.finalURL(prefix: prefix, directory: outputDirectory), timed: timedURL)
                }
                fact.resultRun = try JSONFile.read(
                    FinalizeResult.self, from: CaptureSessionPaths.finalizeResultURL(sessionDirectory: directory))?.run
                fact.failureCount = try FinalizeAttempts.read(sessionDirectory: directory)
            } catch {
                errors.append("\(prefix): \(error)")
            }
            facts.append(fact)
        }
        return (facts, errors)
    }

    private static func isStale(final: URL, timed: URL) -> Bool {
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        guard let timedDate = modified(timed) else { return false }
        guard let finalDate = modified(final) else { return true }
        return finalDate < timedDate
    }
}
