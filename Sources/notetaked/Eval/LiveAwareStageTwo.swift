import Foundation
import NotetakeCore
import NotetakeEngine

/// ライブ（L1 / L2）が確定した1発話。時刻は音声の先頭からのms
struct LiveUtterance: Equatable {
    var startMS: Int
    var endMS: Int
    var l1Text: String
    /// 合成（L2）の文。合成の結果が無い（失敗・待ち行列の見送り）発話はnil
    var l2Text: String?
    /// L1の文のrun単位の時間範囲（音声の先頭からのms）。1つの文が複数の確定版にまたがる時の切り分けに使う
    var runs: [TranscriptRun] = []
}

/// 収録後の一括認識（L3）の1発話。時刻は音声の先頭からのms
struct BatchUtterance: Equatable {
    var startMS: Int
    var endMS: Int
    /// 合成なし（一段目）の文
    var stageOneText: String
    /// 二段目の合成の結果。結果が無い発話はnil
    var outcome: FusionOutcome?
}

/// 層`batch-L3-live`の文。ライブの発話を二段目の確定へ反映する規則は、本番の二段目と同じ
/// （照合は`StageTwoPlan.liveSentences` / `liveSlices`、不採用の時の倒し先は`FusionOutcome.revisionRecord(liveFallback:)`、
/// 合成の文脈へ使う倒し先は`StageTwoFusion.run(keptFallbacks:)`）。
/// 本番は`timed.jsonl`の壁時計の範囲で照合するが、評価は音声の先頭からのmsで照合する（起点が揃っていれば同じ規則）
enum LiveAwareStageTwo {
    /// 一括認識の発話ごとの、対応するライブの文（キーは`batch`の添字）
    static func sentences(spans: [StageTwoPlan.Span], live: [LiveUtterance]) -> [Int: String] {
        StageTwoPlan.liveSentences(
            finals: spans,
            lives: live.map {
                StageTwoPlan.LiveSentence(
                    span: StageTwoPlan.Span(start: Int64($0.startMS), end: Int64($0.endMS)), text: $0.l2Text ?? $0.l1Text,
                    runs: $0.runs)
            })
    }

    /// 合成が不採用で、ライブの文へ倒してよい発話の添字
    private static func eligible(_ batch: [BatchUtterance]) -> Set<Int> {
        Set(batch.indices.filter { batch[$0].outcome?.usesLiveFallback == true })
    }

    /// 発話の文をつないだ文。合成が不採用で、対応するライブの文があれば、一括認識の文の代わりにそれを使う
    static func text(batch: [BatchUtterance], live: [LiveUtterance]) -> String {
        let finals = batch.map { StageTwoPlan.Span(start: Int64($0.startMS), end: Int64($0.endMS)) }
        var sentences = sentences(spans: finals, live: live)
        // ライブの1文が複数の発話にまたがる時は、不採用の発話だけ、runの時間範囲で切り分けて倒す（行ごとに独立）
        let slices = StageTwoPlan.liveSlices(
            finals: finals,
            lives: live.map {
                StageTwoPlan.LiveRuns(span: StageTwoPlan.Span(start: Int64($0.startMS), end: Int64($0.endMS)), runs: $0.runs)
            },
            eligible: eligible(batch), matched: Set(sentences.keys))
        sentences.merge(slices) { matched, _ in matched }
        return batch.enumerated().map { index, utterance -> String in
            guard let outcome = utterance.outcome else { return utterance.stageOneText }
            return outcome.revisionRecord(
                segment: UUID(), l1Text: utterance.stageOneText, layer: .L3, liveFallback: sentences[index]
            ).text
        }.joined()
    }
}
