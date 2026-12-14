import Foundation

/// 二段目（発話ごとの合成）の残りの判断。`timed.jsonl`の記録と`candidates.jsonl`の行から決める純粋関数
public enum StageTwoPlan {
    /// 取り込み済みの最新の確定版の発話（id → 合成前の文）。描画に使う確定版の`seg`だけを数える
    public static func finalTexts(records: [Record]) -> [UUID: String] {
        let runs = FinalizedRuns(records: records)
        var texts: [UUID: String] = [:]
        for record in records {
            guard case .segment(let segment) = record, segment.pass == .final, runs.includes(record) else { continue }
            texts[segment.id] = segment.text
        }
        return texts
    }

    /// 取り込み済みの最新の確定版の発話の開始時刻（壁時計のepoch ms）。mic / systemの音声先頭からのmsは
    /// sourceごとに原点が違うので、発話を時系列に並べる時はこちらを使う（取り込みが付けた時刻）
    public static func finalStarts(records: [Record]) -> [UUID: Int64] {
        let runs = FinalizedRuns(records: records)
        var starts: [UUID: Int64] = [:]
        for record in records {
            guard case .segment(let segment) = record, segment.pass == .final, runs.includes(record) else { continue }
            starts[segment.id] = segment.start + segment.clockOffsetMS
        }
        return starts
    }

    /// L3の改訂を既に書いた発話のid
    public static func revisedIDs(records: [Record]) -> Set<UUID> {
        var ids: Set<UUID> = []
        for record in records {
            if case .revision(let revision) = record, revision.layer == .L3 { ids.insert(revision.segment) }
        }
        return ids
    }

    /// 合成が済んだ発話のid。`.kept(.unavailable)`のL3の改訂は、modelが使えるようになったら書き直すので数えない
    public static func settledIDs(records: [Record]) -> Set<UUID> {
        var ids: Set<UUID> = []
        for record in records {
            if case .revision(let revision) = record, revision.layer == .L3, revision.kept != "unavailable" {
                ids.insert(revision.segment)
            }
        }
        return ids
    }

    /// 二段目の仕事が残っている行。取り込み済みの確定版に無い発話（確定し直しで置き換わった古い行）は数えない。
    /// 合成の結果が無い行と、結果はあるのにL3の改訂が`timed.jsonl`に無い行（改訂を書く前に落ちた）の両方。
    /// `.kept(.unavailable)`の行は、`retryUnavailable`の時（modelが使える時）だけ数える。
    /// modelが無いまま数えると、回復のたびに仕事を積み直し続ける
    public static func remaining(
        records: [Record], lines: [CandidatesLine], retryUnavailable: Bool = false
    ) -> [CandidatesLine] {
        let active = finalTexts(records: records)
        let revised = revisedIDs(records: records)
        let settled = settledIDs(records: records)
        return lines.filter { line in
            guard active[line.utterance] != nil else { return false }
            guard let fused = line.fused else { return true }
            // 結果が`unavailable`の行は、改訂があれば済み（modelがあれば合成し直す）。それ以外の結果の行は、
            // `unavailable`でない改訂が`timed.jsonl`に反映されて初めて済み。合成し直しの途中で落ちると、
            // 結果は`candidates.jsonl`にあり、`timed.jsonl`には前の`unavailable`の改訂だけが残る
            if fused.isUnavailable { return !revised.contains(line.utterance) || retryUnavailable }
            return !settled.contains(line.utterance)
        }
    }

    // MARK: - ライブの文との照合

    /// 時刻の範囲（半開区間`[start, end)`）。ms単位なら起点は問わず、照合する2組が同じ起点であればよい
    public struct Span: Equatable, Sendable {
        public var start: Int64
        public var end: Int64

        public init(start: Int64, end: Int64) {
            self.start = start
            self.end = end
        }

        var duration: Int64 { max(0, end - start) }

        func overlap(with other: Span) -> Int64 {
            max(0, min(end, other.end) - max(start, other.start))
        }

        /// 重なりが短い方の長さの半分以上か（端が1msだけ触れる別の発話を同じ発話にしない）
        func belongs(to other: Span) -> Bool {
            let overlap = overlap(with: other)
            return overlap > 0 && overlap * 2 >= min(duration, other.duration)
        }
    }

    /// ライブの1発話。`text`はライブの合成（L2）の文で、まだ届いていなければL1の文
    public struct LiveSentence: Equatable, Sendable {
        public var span: Span
        public var text: String

        public init(span: Span, text: String) {
            self.span = span
            self.text = text
        }
    }

    /// 確定版の発話に対応するライブの文。`segments`は、つないだライブの`seg`のid（開始の昇順）
    public struct LiveMatch: Equatable, Sendable {
        public var text: String
        public var segments: [UUID]
    }

    /// 確定版の発話（`finals`）ごとに、対応するライブの文の添字（`lives`の中の、開始の昇順）を返す（キーは`finals`の添字）。
    /// 対応づけは1対1と多対1（ライブの複数の文が1つの確定版に収まる）だけ。
    /// 確定版は話者の交代で割れ、ライブは無音で区切るので、区切りが違う。1つのライブの文が複数の確定版にまたがる時は、
    /// どの確定版にも文を割り振れない（割り振ると、他の発話の文が混ざる）ので対応づけず、今の動き（一括認識の文）にする。
    /// ライブの文が確定版の一部しか覆わない時（ライブが取りこぼした）も、欠けた文になるので対応づけない
    public static func liveMatchIndices(finals: [Span], lives: [LiveSentence]) -> [Int: [Int]] {
        var assigned: [Int: [Int]] = [:]
        var split: Set<Int> = []
        for (j, live) in lives.enumerated() where !isBlank(live.text) {
            let owners = finals.indices.filter { finals[$0].belongs(to: live.span) }
            if owners.count > 1 { split.formUnion(owners) }
            if owners.count == 1 { assigned[owners[0], default: []].append(j) }
        }
        var matched: [Int: [Int]] = [:]
        for (i, indices) in assigned where !split.contains(i) {
            let overlapped = indices.reduce(Int64(0)) { $0 + finals[i].overlap(with: lives[$1].span) }
            let liveDuration = indices.reduce(Int64(0)) { $0 + lives[$1].span.duration }
            guard overlapped * 2 >= finals[i].duration, overlapped * 2 >= liveDuration else { continue }
            matched[i] = indices.sorted { lives[$0].span.start < lives[$1].span.start }
        }
        return matched
    }

    /// `liveMatchIndices`で対応したライブの文をつないだ文（キーは`finals`の添字）
    public static func liveSentences(finals: [Span], lives: [LiveSentence]) -> [Int: String] {
        liveMatchIndices(finals: finals, lives: lives).mapValues { indices in
            join(indices.map { lives[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
    }

    /// ライブの1発話のL1の文を、時間範囲つきのrunで持つもの。1つのライブの文が複数の確定版にまたがる時に、
    /// 確定版の境界で切り分けるのに使う（L2の文は時間範囲を持たないので使えない）
    public struct LiveRuns: Equatable, Sendable {
        public var span: Span
        public var runs: [TranscriptRun]

        public init(span: Span, runs: [TranscriptRun]) {
            self.span = span
            self.runs = runs
        }
    }

    /// 1つのライブの文が複数の確定版にまたがる（1対多）時の、確定版ごとのライブの文の切り出し（キーは`finals`の添字）。
    /// - `eligible`: ライブの文へ倒してよい確定版（合成が不採用で、`unavailable`でないもの）。
    ///   ライブの文にまたがる確定版のうち1つでも含まれなければ、そのライブの文は使わない
    ///   （合成が採用された行の文は、ライブの文と別の文のままなので、残りだけ倒すと文が欠けたり重なったりする）
    /// - `matched`: `liveMatchIndices`で既に対応した確定版。1対1・多対1の規則を優先し、ここには切り出さない
    /// - 各runは、重なりが最も長い確定版へ割り当てる（どれにも重ならないrunは、時間が最も近い確定版）。
    ///   切り出した文が空になる確定版が1つでもあれば、そのライブの文は使わない。runが無いライブの文も使わない
    public static func liveSlices(
        finals: [Span], lives: [LiveRuns], eligible: Set<Int>, matched: Set<Int>
    ) -> [Int: String] {
        var claimed: [Int: Int] = [:]
        var rows: [Int: [Int]] = [:]
        for (j, live) in lives.enumerated() where !live.runs.isEmpty {
            let owners = finals.indices.filter { finals[$0].belongs(to: live.span) }
            guard owners.count >= 2 else { continue }
            rows[j] = owners
            for owner in owners { claimed[owner, default: 0] += 1 }
        }
        var slices: [Int: String] = [:]
        for (j, owners) in rows {
            // 1つの確定版を2つのライブの文が取り合う形は切り分けられない
            guard owners.allSatisfy({ eligible.contains($0) && !matched.contains($0) && claimed[$0] == 1 }) else {
                continue
            }
            var texts = [Int: String]()
            for run in lives[j].runs {
                let span = Span(start: run.startMS, end: run.endMS)
                let owner = owners.max { lhs, rhs in
                    (finals[lhs].overlap(with: span), -distance(finals[lhs], span))
                        < (finals[rhs].overlap(with: span), -distance(finals[rhs], span))
                }
                if let owner { texts[owner, default: ""] += run.text }
            }
            let trimmed = owners.map { texts[$0, default: ""].trimmingCharacters(in: .whitespacesAndNewlines) }
            guard trimmed.allSatisfy({ !$0.isEmpty }) else { continue }
            for (owner, text) in zip(owners, trimmed) { slices[owner] = text }
        }
        return slices
    }

    /// 2つの範囲の間の距離（重なれば0）
    private static func distance(_ a: Span, _ b: Span) -> Int64 {
        max(0, max(a.start, b.start) - min(a.end, b.end))
    }

    /// `timed.jsonl`の記録から、取り込み済みの確定版の発話ごとの、対応するライブの文。
    /// 同じdevice・sourceのライブの`seg`（`pass`の無いもの）と、壁時計（`start + clockOffsetMS`）で照合する。
    /// ライブの文は、L2の改訂があればその文、無ければL1の文
    public static func liveMatches(records: [Record]) -> [UUID: LiveMatch] {
        let runs = FinalizedRuns(records: records)
        var l2Texts: [UUID: String] = [:]
        for case .revision(let revision) in records where revision.layer == .L2 && !isBlank(revision.text) {
            l2Texts[revision.segment] = revision.text
        }
        struct Key: Hashable {
            var device: String
            var source: Source
        }
        var finals: [Key: [Segment]] = [:]
        var lives: [Key: [Segment]] = [:]
        for case .segment(let segment) in records {
            let key = Key(device: segment.device, source: segment.source)
            if segment.pass == .final {
                if runs.includes(.segment(segment)) { finals[key, default: []].append(segment) }
            } else if segment.pass == nil {
                lives[key, default: []].append(segment)
            }
        }
        func span(_ segment: Segment) -> Span {
            Span(start: segment.start + segment.clockOffsetMS, end: segment.end + segment.clockOffsetMS)
        }
        var matches: [UUID: LiveMatch] = [:]
        for (key, finalSegments) in finals {
            guard let liveSegments = lives[key] else { continue }
            let sentences = liveSegments.map { LiveSentence(span: span($0), text: l2Texts[$0.id] ?? $0.text) }
            let matched = liveMatchIndices(finals: finalSegments.map(span), lives: sentences)
            for (index, indices) in matched {
                matches[finalSegments[index].id] = LiveMatch(
                    text: join(indices.map { sentences[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) }),
                    segments: indices.map { liveSegments[$0].id })
            }
        }
        return matches
    }

    /// `timed.jsonl`の記録から、1対多（ライブの1文が複数の確定版にまたがる）の確定版ごとの、切り分けたライブの文。
    /// 照合・割り当ては`liveSlices(finals:lives:eligible:matched:)`と同じ（評価の`batch-L3-live`も同じ関数を使う）。
    /// - Parameter eligible: ライブの文へ倒してよい確定版のid（合成が不採用で、`unavailable`でないもの）
    public static func liveSlices(records: [Record], eligible: Set<UUID>) -> [UUID: String] {
        let runs = FinalizedRuns(records: records)
        struct Key: Hashable {
            var device: String
            var source: Source
        }
        var finals: [Key: [Segment]] = [:]
        var lives: [Key: [Segment]] = [:]
        for case .segment(let segment) in records {
            let key = Key(device: segment.device, source: segment.source)
            if segment.pass == .final {
                if runs.includes(.segment(segment)) { finals[key, default: []].append(segment) }
            } else if segment.pass == nil {
                lives[key, default: []].append(segment)
            }
        }
        func span(_ segment: Segment) -> Span {
            Span(start: segment.start + segment.clockOffsetMS, end: segment.end + segment.clockOffsetMS)
        }
        var l2Texts: [UUID: String] = [:]
        for case .revision(let revision) in records where revision.layer == .L2 && !isBlank(revision.text) {
            l2Texts[revision.segment] = revision.text
        }
        var slices: [UUID: String] = [:]
        for (key, finalSegments) in finals {
            guard let liveSegments = lives[key] else { continue }
            let finalSpans = finalSegments.map(span)
            // 1対1・多対1で対応した確定版は、そちらの規則を優先する（`liveMatches`と同じ入力で求める）
            let matched = liveMatchIndices(
                finals: finalSpans,
                lives: liveSegments.map { LiveSentence(span: span($0), text: l2Texts[$0.id] ?? $0.text) })
            let found = liveSlices(
                finals: finalSpans,
                lives: liveSegments.map {
                    let offset = $0.clockOffsetMS
                    return LiveRuns(
                        span: span($0),
                        runs: ($0.runs ?? []).map {
                            TranscriptRun(text: $0.text, startMS: $0.startMS + offset, endMS: $0.endMS + offset)
                        })
                },
                eligible: Set(finalSegments.indices.filter { eligible.contains(finalSegments[$0].id) }),
                matched: Set(matched.keys))
            for (index, text) in found { slices[finalSegments[index].id] = text }
        }
        return slices
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 文をつなぐ。日本語は区切りなし、英数字どうしが隣り合う所だけ空白を入れる
    private static func join(_ sentences: [String]) -> String {
        var result = ""
        for sentence in sentences {
            if let last = result.last, let first = sentence.first, last.isASCII, first.isASCII,
                last.isLetter || last.isNumber, first.isLetter || first.isNumber
            {
                result += " "
            }
            result += sentence
        }
        return result
    }
}
