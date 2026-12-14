@preconcurrency import AVFoundation
import CoreML
import Foundation
import NotetakeCore
import NotetakeEngine

/// 評価する話者分離の1設定。`spec`の書式は`<kind>[:<key>=<value>,...]`（例は`offline:threshold=0.8,speakers=ref`）。
/// `kind`はFluidAudioの既定の調整値から始め、`default`は今の既定、`baseline`は改修前の既定から始める。
/// keyは`threshold` / `givenThreshold` / `fa` / `minSeg` / `minOn` / `minOff` / `onset` / `offset` /
/// `minSpeakers` / `maxSpeakers` / `constrained`（`0`か`1`。同じ小片の話者を別のclusterへ割り当てるか）/
/// `merge`（話者分離の後に、centroidのcos類似度がこの値以上の話者を併合する）/
/// `speakers`（`ref`は正解の人数を渡す。`sortformer`はSortformerが数えた人数を`minSpeakers`にする。評価だけの組み合わせ）
struct DiarizationVariant: Sendable, Equatable {
    var kind: DiarizerKind
    var tuning: DiarizerTuning
    /// 正解の話者数を`speakers`として渡すか
    var givesSpeakerCount: Bool
    /// Sortformerが数えた人数を`minSpeakers`にするか。本番の既定には入れていない評価だけの組み合わせ
    /// （offlineの前にSortformerを走らせる分、確定の時間が伸びるため）
    var floorsWithSortformer: Bool

    init(kind: DiarizerKind, tuning: DiarizerTuning, givesSpeakerCount: Bool = false, floorsWithSortformer: Bool = false) {
        self.kind = kind
        self.tuning = tuning
        self.givesSpeakerCount = givesSpeakerCount
        self.floorsWithSortformer = floorsWithSortformer
    }

    var label: String {
        let base = DiarizerTuning.fluidAudioDefault
        var parts: [String] = []
        func add<T: Equatable & CustomStringConvertible>(_ key: String, _ value: T, _ other: T) {
            if value != other { parts.append("\(key)=\(value)") }
        }
        add("threshold", tuning.clusteringThreshold, base.clusteringThreshold)
        add("givenThreshold", tuning.clusteringThresholdWithSpeakers, base.clusteringThresholdWithSpeakers)
        add("minOn", tuning.minDurationOn, base.minDurationOn)
        add("minOff", tuning.minDurationOff, base.minDurationOff)
        add("fa", tuning.vbxFa, base.vbxFa)
        add("minSeg", tuning.minSegmentDuration, base.minSegmentDuration)
        add("onset", tuning.onsetThreshold, base.onsetThreshold)
        add("offset", tuning.offsetThreshold, base.offsetThreshold)
        if let minSpeakers = tuning.minSpeakers { parts.append("minSpeakers=\(minSpeakers)") }
        if let maxSpeakers = tuning.maxSpeakers { parts.append("maxSpeakers=\(maxSpeakers)") }
        if !tuning.constrainedAssignment { parts.append("constrained=0") }
        if let merge = tuning.mergeCosineSimilarity { parts.append("merge=\(merge)") }
        if givesSpeakerCount { parts.append("speakers=ref") }
        if floorsWithSortformer { parts.append("speakers=sortformer") }
        return parts.isEmpty ? kind.rawValue : "\(kind.rawValue):\(parts.joined(separator: ","))"
    }

    init?(spec: String) {
        let halves = spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = halves.first else { return nil }
        let start: DiarizationVariant
        switch first {
        case "default": start = DiarizationEval.current
        case "baseline": start = DiarizationEval.baseline
        default:
            guard let kind = DiarizerKind(rawValue: String(first)) else { return nil }
            start = DiarizationVariant(kind: kind, tuning: .fluidAudioDefault)
        }
        let kind = start.kind
        var tuning = start.tuning
        var gives = false
        var floors = false
        if halves.count == 2, !halves[1].isEmpty {
            for pair in halves[1].split(separator: ",") {
                let keyValue = pair.split(separator: "=", maxSplits: 1)
                guard keyValue.count == 2 else { return nil }
                let (key, value) = (keyValue[0], keyValue[1])
                if key == "speakers" {
                    guard value == "ref" || value == "sortformer" else { return nil }
                    gives = value == "ref"
                    floors = value == "sortformer"
                    continue
                }
                guard let number = Double(value) else { return nil }
                switch key {
                case "threshold": tuning.clusteringThreshold = number
                case "minOn": tuning.minDurationOn = number
                case "minOff": tuning.minDurationOff = number
                case "givenThreshold": tuning.clusteringThresholdWithSpeakers = number
                case "fa": tuning.vbxFa = number
                case "minSeg": tuning.minSegmentDuration = number
                case "onset": tuning.onsetThreshold = Float(number)
                case "offset": tuning.offsetThreshold = Float(number)
                case "minSpeakers", "maxSpeakers":
                    guard number >= 1, number == number.rounded() else { return nil }
                    if key == "minSpeakers" { tuning.minSpeakers = Int(number) } else { tuning.maxSpeakers = Int(number) }
                case "constrained":
                    guard number == 0 || number == 1 else { return nil }
                    tuning.constrainedAssignment = number == 1
                case "merge":
                    guard number > 0, number <= 1 else { return nil }
                    tuning.mergeCosineSimilarity = number
                default: return nil
                }
            }
        }
        self.init(kind: kind, tuning: tuning, givesSpeakerCount: gives, floorsWithSortformer: floors)
    }
}
