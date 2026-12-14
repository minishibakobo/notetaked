import Foundation
import NotetakeCore

/// 同じ生音声をS（`SpeechTranscriber`）とD（`DictationTranscriber`）で一括認識し、
/// Sの確定ごとに、時刻の重なるDの確定を組にして返す。組は収録後の合成（二段目）の入力になる
public enum DualBatchRecognizer {
    public typealias Item = (phrase: TranscribedPhrase, candidates: [FusionCandidate])

    #if canImport(Speech)
    /// - `glossary`は認識に渡さない（ja-JPでは`contextualStrings`が効かないため。合成のpromptで使う）
    /// - `.single`、またはDの用意・認識に失敗した時は、Sの候補だけを返す。Dの失敗は`log`で知らせる
    /// - 返す`phrase`は、テキストが空でないSの確定だけ（`candidates`の先頭がその候補、残りがDの候補）
    @available(macOS 26, iOS 26, *)
    public static func transcribe(
        source: MappedPCMSampleSource, locale: Locale, glossary: Glossary, mode: DualLiveRecognizer.Mode,
        log: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [Item] {
        var dictation: (any BatchRecognizer)?
        if mode == .dual {
            do {
                try await SystemLiveRecognizer.ensureDictationAssets(locale: locale)
                dictation = SystemBatchRecognizer(locale: locale, engine: .dictation)
            } catch {
                log("Dを始められないため、Sだけで認識する: \(error)")
            }
        }
        return try await transcribe(
            source: source, speech: SystemBatchRecognizer(locale: locale, engine: .speech), dictation: dictation,
            log: log, progress: progress)
    }
    #endif

    /// 認識を差し替えられる入口。SとDを並行に走らせる。Sの失敗は投げ、Dの失敗はSだけにして続ける
    public static func transcribe(
        source: MappedPCMSampleSource, speech: any BatchRecognizer, dictation: (any BatchRecognizer)?,
        log: @escaping @Sendable (String) -> Void = { _ in },
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [Item] {
        let mix = ProgressMix(count: dictation == nil ? 1 : 2, report: progress)
        async let speechPhrases = speech.recognize(source: source) { mix.update(0, $0) }
        async let dictationPhrases: [TranscribedPhrase] = {
            guard let dictation else { return [] }
            do {
                return try await dictation.recognize(source: source) { mix.update(1, $0) }
            } catch {
                if CancellationJudge.isCancellation(error) { throw error }
                log("Dの認識に失敗したため、Sだけで認識する: \(error)")
                mix.update(1, 1)
                return []
            }
        }()
        let (speechResult, dictationResult) = try await (speechPhrases, dictationPhrases)
        return pair(speech: speechResult, dictation: dictationResult)
    }

    /// Sの確定ごとに、Dの確定を組にする（`CandidateAligner`。Dは長さの8割以上が収まるSにだけ付ける）
    static func pair(speech: [TranscribedPhrase], dictation: [TranscribedPhrase]) -> [Item] {
        var aligner = CandidateAligner(secondaryMustBeMostlyInside: true)
        var items: [(id: UUID, phrase: TranscribedPhrase)] = []
        for phrase in speech {
            guard let candidate = candidate(of: phrase, engine: .speech) else { continue }
            let id = UUID()
            items.append((id, phrase))
            aligner.addPrimary(candidate, id: id, nowMS: 0)
        }
        let speechSpans = items.compactMap { candidate(of: $0.phrase, engine: .speech) }
            .map { StageTwoPlan.Span(start: $0.startMS, end: $0.endMS) }
        for phrase in dictation {
            for piece in sliced(phrase, by: speechSpans) {
                guard let candidate = candidate(of: piece, engine: .dictation) else { continue }
                aligner.addSecondary(candidate, nowMS: 0)
            }
        }
        // 待ちを使い切った扱いで、残りを全部出す
        var due: [UUID: (primary: FusionCandidate, secondaries: [FusionCandidate])] = [:]
        for entry in aligner.due(nowMS: Int64.max / 4) {
            due[entry.id] = (entry.primary, entry.secondaries)
        }
        return items.compactMap { item in
            guard let entry = due[item.id] else { return nil }
            return (item.phrase, [entry.primary] + entry.secondaries)
        }
    }

    /// Dの句が複数のSの句にまたがる時、Dのrunを、runの時間の大半が入るSの句ごとに切る（句ごとのDの文は、その句のrunだけ）。
    /// 切らずに全文を付けると、合成がDの全文を出して他の句の内容と重複する。
    /// runに時間が無い（複数のrunのどれかが句全体と同じ範囲）か、runが1つ以下の時は切れないので、そのまま返す
    /// （組にする時の「Dの8割以上が収まる句にだけ付ける」規則が、またがるDを外す）
    static func sliced(_ phrase: TranscribedPhrase, by speechSpans: [StageTwoPlan.Span]) -> [TranscribedPhrase] {
        guard phrase.runs.count > 1, let first = phrase.runs.first, speechSpans.count > 1 else { return [phrase] }
        let span = StageTwoPlan.Span(start: phrase.runs.map(\.startMS).min() ?? first.startMS, end: phrase.runs.map(\.endMS).max() ?? first.endMS)
        guard !phrase.runs.contains(where: { $0.startMS <= span.start && $0.endMS >= span.end }) else { return [phrase] }
        let assigned = StageTwoPlan.assignRuns(phrase.runs, in: span, rows: speechSpans)
        guard assigned.count > 1 else { return [phrase] }
        return assigned.keys.sorted().map { TranscribedPhrase(runs: assigned[$0] ?? [], confidence: phrase.confidence) }
    }

    private static func candidate(of phrase: TranscribedPhrase, engine: FusionCandidate.Engine) -> FusionCandidate? {
        let text = phrase.runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let first = phrase.runs.first else { return nil }
        return FusionCandidate(
            engine: engine, text: text, startMS: first.startMS, endMS: phrase.runs.map(\.endMS).max() ?? first.endMS,
            confidence: phrase.confidence)
    }
}

/// 2系統の進捗の平均を、割合が変わるたびに報告する
private final class ProgressMix: @unchecked Sendable {
    private let lock = NSLock()
    private var fractions: [Double]
    private let report: @Sendable (Double) -> Void

    init(count: Int, report: @escaping @Sendable (Double) -> Void) {
        fractions = Array(repeating: 0, count: count)
        self.report = report
    }

    func update(_ index: Int, _ fraction: Double) {
        let mean = lock.withLock {
            fractions[index] = min(1, max(0, fraction))
            return fractions.reduce(0, +) / Double(fractions.count)
        }
        report(mean)
    }
}
