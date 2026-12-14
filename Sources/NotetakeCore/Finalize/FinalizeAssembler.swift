import Foundation

public enum FinalizeAssemblyError: Error, Equatable {
    /// `.meta.jsonl`にanchorが無く、sampleを壁時計へ直せない
    case noAnchor(Source)
}

/// 1つのsourceの文字起こし、話者の区間、時刻の対応から、`FinalizeSourceResult`を組み立てる純粋関数
public enum FinalizeAssembler {
    /// 発話の抜粋の最大文字数
    public static let excerptLength = 40

    /// - `phrases`と`turns`の時刻は音声の先頭からのms。sample番号へ直し、`timeline`で壁時計と入力機器を求める
    /// - `levelDBFS`は発話のsample範囲の音量を返す
    /// - systemの入力機器は`InputDevice.system`。micでdevice行が無ければ`fallbackInput`
    public static func sourceResult(
        source: Source,
        phrases: [TranscribedPhrase],
        turns: [SpeakerTurn],
        centroids: [String: [Float]],
        timeline: CaptureTimeline,
        levelDBFS: (Range<Int64>) -> Double,
        fallbackInput: InputDevice,
        makeID: () -> UUID = { UUID() }
    ) throws -> FinalizeSourceResult {
        var utterances: [FinalizeUtterance] = []
        for item in SpeakerAssigner.assign(phrases: phrases, turns: turns) {
            let startSample = CapturePCM.samples(forMS: item.startMS)
            let endSample = max(startSample, CapturePCM.samples(forMS: item.endMS))
            guard let start = timeline.ms(atSample: startSample), let end = timeline.ms(atSample: endSample) else {
                throw FinalizeAssemblyError.noAnchor(source)
            }
            let input =
                source == .system
                ? InputDevice.system : (timeline.device(atSample: startSample) ?? fallbackInput)
            utterances.append(
                FinalizeUtterance(
                    id: makeID(), speaker: item.speaker, start: start, end: max(start, end), text: item.text,
                    confidence: item.confidence, levelDBFS: levelDBFS(startSample..<endSample), input: input,
                    direction: timeline.dominantDirection(inSamples: startSample..<endSample)))
        }

        var speakers: [FinalizeSpeaker] = []
        var seen: Set<String> = []
        for utterance in utterances {
            guard let local = utterance.speaker, seen.insert(local).inserted else { continue }
            let seconds = turns.filter { $0.speaker == local }.reduce(0.0) {
                $0 + Double($1.endMS - $1.startMS) / 1000
            }
            speakers.append(
                FinalizeSpeaker(
                    local: local, seconds: seconds, excerpt: String(utterance.text.prefix(excerptLength)),
                    firstStartMS: utterance.start, centroid: centroids[local] ?? []))
        }
        return FinalizeSourceResult(source: source, utterances: utterances, speakers: speakers)
    }
}
