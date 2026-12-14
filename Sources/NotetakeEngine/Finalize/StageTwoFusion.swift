import Foundation
import NotetakeCore

/// 収録後の確定（L3）の二段目。`candidates.jsonl`の発話ごとに、2系統の候補を端末上のLLMで1文に合成する。
/// ライブの`FusionWorker`と違い、待ち行列も諦める上限も持たず、全行を直列に合成する（一段目の`final.md`が既にあるため、
/// 所要時間に上限を設けない）。1件ごとの規則（空の候補・timeout・作りすぎ検査）は`FusionExecution`でライブと共有する。
/// 候補の`alternatives`は使わない（spikeで合成のCERが悪化した）
public enum StageTwoFusion {
    /// 合成への文脈にする直前の発話の数
    private static let contextLimit = 5

    /// 合成の結果を行ごとに`candidates.jsonl`へ追記し、全行の結果を返す。
    /// 結果のある行は読み直すだけでmodelを呼ばないので、途中で落ちた後の再実行は続きから始まる。
    /// ただし`.kept(.unavailable)`の結果は、modelがあれば合成し直す（modelが無かった時の暫定の結果のため）。
    /// - Parameter fusion: 端末で1つの合成の入口。modelが無ければ（Apple Intelligenceが無効）modelを呼ばず、
    ///   合成していない行を`.kept(.unavailable)`にする。1件ずつ、ライブの合成と譲り合う（ライブの待ち行列が空の時だけ進む）。
    ///   待つ間に取り消されたら`CancellationError`
    /// - Parameter only: 指定すれば、その発話の行だけを扱う（確定し直しで置き換わった古い行を合成しない）
    /// - Parameter startTimes: 発話の時系列順に使う、発話ごとの共通の時刻。無い発話は候補の`startMS`
    ///   （sourceごとの音声先頭からのms）で並べる。mic / systemは音声の始点が違うので、呼び出し側が
    ///   取り込み済みの壁時計の時刻を渡す
    /// - Parameter keptFallbacks: 発話ごとの、合成が不採用の時にL3の文にするライブの文。
    ///   不採用の発話の直前の文脈は、一括認識の文ではなくこの文にする（確定する文と文脈を揃える）
    /// - Parameter timeout: 1件ごとのmodelの待ち
    /// - Parameter progress: 結果が出た行の割合（0...1）。済んでいる行は数えない
    public static func run(
        candidatesURL: URL, fusion: FusionService, glossary: Glossary, only: Set<UUID>? = nil,
        startTimes: [UUID: Int64] = [:], keptFallbacks: [UUID: String] = [:], timeout: Duration = .seconds(10),
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [UUID: FusionOutcome] {
        let model = await fusion.currentModel()
        let lines = try CandidatesFile.read(from: candidatesURL).filter { only?.contains($0.utterance) ?? true }
        // 文脈は発話の時系列順。2つのsourceの行が混ざっていても、直前の発話を並べられる
        func time(_ line: CandidatesLine) -> Int64 { startTimes[line.utterance] ?? line.primary.startMS }
        let ordered = lines.enumerated().sorted { (time($0.element), $0.offset) < (time($1.element), $1.offset) }
            .map(\.element)
        let total = ordered.filter { needsFusion($0, model: model) }.count
        var done = 0
        var outcomes: [UUID: FusionOutcome] = [:]
        var sentences: [String] = []
        progress(total == 0 ? 1 : 0)
        for line in ordered {
            let outcome: FusionOutcome
            if !needsFusion(line, model: model), let existing = line.fused.flatMap(FusionOutcome.init) {
                outcome = existing
            } else {
                try Task.checkCancellation()
                outcome = try await fuse(
                    line, model: model, fusion: fusion, context: Array(sentences.suffix(contextLimit)),
                    glossary: glossary, timeout: timeout)
                var fused = line
                fused.fused = outcome.candidateFusion
                try CandidatesFile.append(fused, to: candidatesURL)
                done += 1
                progress(Double(done) / Double(total))
            }
            outcomes[line.utterance] = outcome
            let sentence: String
            switch outcome {
            case .fused(let text, _): sentence = text
            case .kept:
                let fallback = outcome.usesLiveFallback ? keptFallbacks[line.utterance] : nil
                sentence = (fallback ?? line.primary.text).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !sentence.isEmpty { sentences.append(sentence) }
        }
        return outcomes
    }

    /// 結果が無い行。`.kept(.unavailable)`の行は、modelが使えるようになったら合成し直す（modelが無いままなら済みのまま）
    private static func needsFusion(_ line: CandidatesLine, model: FusionModel?) -> Bool {
        guard let outcome = line.fused.flatMap(FusionOutcome.init) else { return true }
        if case .kept(.unavailable) = outcome { return model != nil }
        return false
    }

    private static func fuse(
        _ line: CandidatesLine, model: FusionModel?, fusion: FusionService, context: [String], glossary: Glossary,
        timeout: Duration
    ) async throws -> FusionOutcome {
        guard let model else { return .kept(reason: .unavailable) }
        let request = FusionRequest(
            primary: line.primary, secondaries: line.secondaries, context: context, glossary: glossary.all)
        return try await fusion.runStageTwo { await FusionExecution.outcome(model: model, request: request, timeout: timeout) }
    }
}
