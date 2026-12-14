import Foundation

extension FinalizeAssembler {
    /// 一段目の発話（`sourceResult`が組み立てた`utterances`）に、2系統の候補を結びつけた`candidates.jsonl`の行にする。
    /// - `transcribed`は`sourceResult`へ渡したphraseと同じ並びで、`candidates`の先頭がSの候補、残りがDの候補
    /// - 1つのphraseが話者の交代で複数の発話に割れた時は、Dの候補の文を発話ごとに切り分けられないため、
    ///   その発話にはDの候補を付けない（Sだけで合成すると、別の発話の文を混ぜずに済む）
    /// - 結果は`utterances`の並びと1対1。合わなければ（`utterances`が足りなければ）そこで打ち切る
    public static func candidateLines(
        transcribed: [(phrase: TranscribedPhrase, candidates: [FusionCandidate])],
        turns: [SpeakerTurn],
        utterances: [FinalizeUtterance]
    ) -> [CandidatesLine] {
        var lines: [CandidatesLine] = []
        var cursor = 0
        for item in transcribed {
            let parts = SpeakerAssigner.assign(phrases: [item.phrase], turns: turns)
            guard cursor + parts.count <= utterances.count else { break }
            for (offset, part) in parts.enumerated() {
                lines.append(
                    CandidatesLine(
                        utterance: utterances[cursor + offset].id,
                        primary: FusionCandidate(
                            engine: .speech, text: part.text, startMS: part.startMS, endMS: part.endMS,
                            confidence: part.confidence),
                        secondaries: parts.count == 1 ? Array(item.candidates.dropFirst()) : []))
            }
            cursor += parts.count
        }
        return lines
    }
}
