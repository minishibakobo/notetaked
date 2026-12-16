import Foundation

/// record列を畳み込み、segを1つずつutteranceにする純粋な状態機械（1 seg = 1 utterance）。
/// I/Oを持たず、同じrecord列を与えれば常に同じ結果になる（`timed.jsonl`から`fold`で再構成できる）。
/// 別deviceのsegを時間と本文の近さで1つにまとめる処理は持たない。端末は単独で完結し、他の端末の発話は届かない
public struct Reconciler: Sendable {
    public private(set) var utterances: [Utterance] = []          // start昇順
    public private(set) var speakerNames: [String: String] = [:]  // 話者id → 名前
    /// まとめた話者の行き先（`from` → `into`）
    private var mergedInto: [String: String] = [:]

    public init() {}

    /// 1 recordを適用し、追加・変更されたutteranceを返す
    @discardableResult
    public mutating func apply(_ record: Record) -> [Utterance] {
        switch record {
        case .session, .device, .sessionEnd, .finalized:
            return []
        case .speakerName(let rename):
            return applySpeakerName(rename)
        case .speakerMerge(let merge):
            return applySpeakerMerge(merge)
        case .segment(let seg):
            return applySegment(seg)
        case .revision(let revision):
            return applyRevision(revision)
        }
    }

    /// (device, source)の組ごとに、`finalized`の記録がある最新の回の確定版の発話を使い、暫定版と古い回の
    /// 発話を無視する。確定版の無い組は暫定版を使う。名前とまとめは、使っている回の記録だけを当てる
    public static func fold(_ records: [Record]) -> [Utterance] {
        let runs = FinalizedRuns(records: records)
        var reconciler = Reconciler()
        for record in records where runs.includes(record) {
            reconciler.apply(record)
        }
        return reconciler.utterances
    }

    // MARK: - speaker_name

    /// 空の名前は名前の取り消しで、表示は既定の名前（「話者1」等）へ戻る
    private mutating func applySpeakerName(_ rename: SpeakerNameRecord) -> [Utterance] {
        let id = resolve(rename.speaker)
        let name = rename.name.trimmingCharacters(in: .whitespacesAndNewlines)
        speakerNames[id] = name.isEmpty ? nil : name
        var changed: [Utterance] = []
        for i in utterances.indices where utterances[i].speakerID == id {
            utterances[i].speaker = label(speakerID: id, ownerLabel: utterances[i].ownerLabel)
            changed.append(utterances[i])
        }
        return changed
    }

    // MARK: - speaker_merge

    /// `from`の発話を`into`へ移す。`into`に名前が無ければ`from`の名前を引き継ぐ
    private mutating func applySpeakerMerge(_ merge: SpeakerMergeRecord) -> [Utterance] {
        let from = resolve(merge.from)
        let into = resolve(merge.into)
        guard from != into else { return [] }
        mergedInto[from] = into
        if speakerNames[into] == nil {
            speakerNames[into] = speakerNames[from]
        }
        speakerNames[from] = nil
        var changed: [Utterance] = []
        for i in utterances.indices where utterances[i].speakerID == from || utterances[i].speakerID == into {
            utterances[i].speakerID = into
            utterances[i].speaker = label(speakerID: into, ownerLabel: utterances[i].ownerLabel)
            changed.append(utterances[i])
        }
        return changed
    }

    private func resolve(_ id: String) -> String {
        var current = id
        while let next = mergedInto[current] {
            current = next
        }
        return current
    }

    // MARK: - revision

    /// 発話の文を差し替える。対象が無い改訂・L1の改訂・文の無い（または空の）改訂は捨てる。
    /// 合成を不採用にした改訂（`kept`あり）は文を差し替えない。古い収録は不採用の代わりにライブの文（`kept_detail: live`）を
    /// 持つが、それを使わず一段目の文のまま表示する。
    /// 文が元のL1の文へ戻る改訂では`l1Text`を外し、印が残らないようにする
    private mutating func applyRevision(_ revision: RevisionRecord) -> [Utterance] {
        guard revision.layer != .L1 else { return [] }
        guard let i = utterances.firstIndex(where: { $0.sources.contains(revision.segment) }) else { return [] }
        if revision.kept != nil {
            utterances[i].layer = revision.layer
            return [utterances[i]]
        }
        guard let text = revision.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let original = utterances[i].l1Text ?? utterances[i].text
        utterances[i].l1Text = text == original ? nil : original
        utterances[i].text = text
        utterances[i].layer = revision.layer
        return [utterances[i]]
    }

    // MARK: - segment

    private mutating func applySegment(_ seg: Segment) -> [Utterance] {
        guard !utterances.contains(where: { $0.sources.contains(seg.id) }) else { return [] }
        guard !seg.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let utterance = makeUtterance(from: seg, start: seg.start + seg.clockOffsetMS, end: seg.end + seg.clockOffsetMS)
        insertSorted(utterance)
        return [utterance]
    }

    private func makeUtterance(from seg: Segment, start: Int64, end: Int64) -> Utterance {
        var utterance = Utterance(
            id: seg.id,
            start: start,
            end: end,
            speakerID: seg.speaker?.global.map(resolve),
            speaker: "",
            text: seg.text,
            confidence: seg.confidence,
            source: seg.source,
            platform: seg.platform,
            ownerLabel: seg.owner,
            input: seg.input.name,
            sources: [seg.id],
            devices: [seg.device],
            direction: seg.direction,
            layer: seg.layer,
            locationInput: seg.input.name,
            locationPlatform: seg.platform,
            locationSource: seg.source,
            locationDirection: seg.direction,
            locationLevelDBFS: seg.levelDBFS,
            prefix: seg.session
        )
        utterance.speaker = label(speakerID: utterance.speakerID, ownerLabel: utterance.ownerLabel)
        return utterance
    }

    private func label(speakerID: String?, ownerLabel: String) -> String {
        guard let speakerID else { return ownerLabel }
        return speakerNames[speakerID] ?? SpeakerLabel.defaultName(for: speakerID)
    }

    // MARK: - ordered insert

    /// start昇順を保って挿入する。同じstartでは既存（先に挿入済み）が先になる。
    private mutating func insertSorted(_ utterance: Utterance) {
        let index = utterances.firstIndex { $0.start > utterance.start } ?? utterances.count
        utterances.insert(utterance, at: index)
    }
}


extension Reconciler {
    /// 既存の`timed.jsonl`の記録を畳み込み、`device`のsegの最大の`seq`を返す。
    /// serveが収録を途中から引き継ぐ時に、表示と`seq`を続きから始めるために使う
    public static func restore(from records: [Record], device: String) -> (reconciler: Reconciler, lastSeq: Int) {
        var reconciler = Reconciler()
        var lastSeq = 0
        for record in records {
            reconciler.apply(record)
            if case .segment(let segment) = record, segment.device == device {
                lastSeq = max(lastSeq, segment.seq)
            }
        }
        return (reconciler, lastSeq)
    }
}
