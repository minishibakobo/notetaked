import FluidAudio
import Foundation
import NotetakeCore

/// 話者分離の採点。`DiarizationDER`（FluidAudio。NIST md-eval / pyannoteと同じ定義の、10msごとの
/// 誤り率で、話者の対応はHungarian法で最適に付ける）を、`SpeakerTurn`と正解のRTTMへ繋ぐ
enum DiarizationScoring {
    struct Score: Sendable, Equatable {
        /// (取りこぼし + 誤検出 + 取り違え) / 正解の発話の総時間
        var der: Double
        var missSeconds: Double
        var falseAlarmSeconds: Double
        var confusionSeconds: Double
        /// 推定した話者の数（区間のある話者）
        var estimatedSpeakers: Int
        var referenceSpeakers: Int
    }

    /// 正解の区間の境界の前後それぞれ0.25秒を採点から外す（NIST md-evalの`-c 0.25`）
    static let collarSeconds = 0.25

    /// collarは境界の前後それぞれの幅（秒）。FluidAudioの`collar`は両側の合計の幅なので2倍にして渡す
    static func score(
        reference: [SpeakerTurn], hypothesis: [SpeakerTurn], collar: Double = collarSeconds
    ) -> Score {
        func segments(_ turns: [SpeakerTurn]) -> [DERSpeakerSegment] {
            turns.map { DERSpeakerSegment(speaker: $0.speaker, start: Double($0.startMS) / 1000, end: Double($0.endMS) / 1000) }
        }
        let result = DiarizationDER.compute(
            ref: segments(reference), hyp: segments(hypothesis), frameStep: 0.01, collar: collar * 2)
        return Score(
            der: result.der, missSeconds: result.miss, falseAlarmSeconds: result.falseAlarm,
            confusionSeconds: result.confusion, estimatedSpeakers: Set(hypothesis.map(\.speaker)).count,
            referenceSpeakers: Set(reference.map(\.speaker)).count)
    }
}
