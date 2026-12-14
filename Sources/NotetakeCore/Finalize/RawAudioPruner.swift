import Foundation

/// 保持期間を過ぎた生音声の削除の計画。何を消すかを決めるだけで、消すのは呼び出し側
public enum RawAudioPruner {
    /// 収録1つぶんの、削除の判断に要る事実（ディスクの読みは呼び出し側が行う）
    public struct Inspection: Equatable, Sendable {
        /// 確定し直しの依頼の印が残っている
        public var hasRefinalizeMarker: Bool
        /// 生音声（`*.pcm`と`*.meta.jsonl`）
        public var rawFiles: [URL]
        /// 一段目が済んだ時刻（`finalize.json`の更新時刻。無ければ生音声の最新の更新時刻）
        public var finishedAt: Date?
        public var finalizeResult: URL

        public init(hasRefinalizeMarker: Bool, rawFiles: [URL], finishedAt: Date?, finalizeResult: URL) {
            self.hasRefinalizeMarker = hasRefinalizeMarker
            self.rawFiles = rawFiles
            self.finishedAt = finishedAt
            self.finalizeResult = finalizeResult
        }
    }

    public struct Item: Equatable, Sendable {
        public var prefix: String
        /// 消すfile。`finalize.json`も含む（残すと、生音声が無いのに「取り込みの済んでいない結果」に見えるため）。
        /// `session.json`は残す（二段目が端末とownerを辿るため）
        public var files: [URL]
    }

    /// 収録のdirectoryから事実を読む。生音声は`mic` / `system`の`pcm`と`meta`
    public static func inspect(captureDirectory: URL) -> Inspection {
        let sources: [Source] = [.mic, .system]
        func existing(_ urls: [URL]) -> [URL] { urls.filter { FileManager.default.fileExists(atPath: $0.path) } }
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        let rawFiles =
            existing(sources.map { CaptureSessionPaths.pcmURL(sessionDirectory: captureDirectory, source: $0) })
            + existing(sources.map { CaptureSessionPaths.metaURL(sessionDirectory: captureDirectory, source: $0) })
        let result = CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory)
        return Inspection(
            hasRefinalizeMarker: RefinalizeMarker.read(captureDirectory: captureDirectory) != nil,
            rawFiles: rawFiles, finishedAt: modified(result) ?? rawFiles.compactMap(modified).max(),
            finalizeResult: result)
    }

    /// 一段目が済んで`retentionDays`日を過ぎた収録。一段目が済んでいない（確定していない・取り込みの済んでいない
    /// 結果がある）収録、確定し直しの依頼が残っている収録、収録中の収録は消さない
    public static func plan(
        facts: [RawSessionFacts], recordingPrefix: String?, now: Date, retentionDays: Int = RawAudioRetention.days,
        inspect: (String) -> Inspection
    ) -> [Item] {
        let limit = TimeInterval(retentionDays) * 86_400
        var items: [Item] = []
        for fact in facts where fact.prefix != recordingPrefix {
            guard let finalized = fact.latestFinalizedRun, (fact.resultRun ?? 0) <= finalized else { continue }
            let inspection = inspect(fact.prefix)
            guard !inspection.hasRefinalizeMarker, !inspection.rawFiles.isEmpty,
                let finishedAt = inspection.finishedAt, now.timeIntervalSince(finishedAt) > limit
            else { continue }
            items.append(Item(prefix: fact.prefix, files: inspection.rawFiles + [inspection.finalizeResult]))
        }
        return items
    }
}
