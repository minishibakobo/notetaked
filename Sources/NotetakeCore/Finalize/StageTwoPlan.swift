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

    /// ライブの1発話。`text`はライブの合成（L2）の文で、まだ届いていなければL1の文。
    /// `runs`はL1の文のrun単位の時間範囲（L2の文は時間範囲を持たない）。隣の確定版の時間に食い込む時の切り分けに使う
    public struct LiveSentence: Equatable, Sendable {
        public var span: Span
        public var text: String
        public var runs: [TranscriptRun]

        public init(span: Span, text: String, runs: [TranscriptRun] = []) {
            self.span = span
            self.text = text
            self.runs = runs
        }
    }

    /// 確定版の発話に対応するライブの文。`segments`は、つないだライブの`seg`のid（開始の昇順）
    public struct LiveMatch: Equatable, Sendable {
        public var text: String
        public var segments: [UUID]
    }

    /// ライブの文が、対応する確定版の隣の確定版の時間に、これを超えて食い込む時は、runで切り分ける（runが無ければ倒さない）。
    /// 1対1の対応は「重なりが短い方の半分以上」で足りるので、隣の行の語が混ざる余地がある。それを許す食い込みの上限
    public static let neighborOverlapToleranceMS: Int64 = 300

    /// 確定版（`finals`）ごとに、対応するライブの文の添字（`lives`の中の、開始の昇順）を返す（キーは`finals`の添字）。
    /// 対応づけは1対1と多対1（ライブの複数の文が1つの確定版に収まる）だけ。
    /// 確定版は話者の交代で割れ、ライブは無音で区切るので、区切りが違う。1つのライブの文が複数の確定版にまたがる時は、
    /// どの確定版にも文を割り振れない（割り振ると、他の発話の文が混ざる）ので対応づけない（`liveSlices`が別に扱う）。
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

    /// `liveMatchIndices`で対応した確定版ごとの、ライブの文（キーは`finals`の添字）と、つないだライブの添字。
    /// ライブの文が隣の確定版の時間に`neighborOverlapToleranceMS`を超えて食い込む時は、そのライブの文のL1のrunのうち
    /// この確定版に最も重なるrunだけをつなぐ（隣の行の語をこの行に入れない）。runが無ければ、この確定版は倒さない。
    /// 対応に入っていない別のライブの文が行に食い込む時（`isLone`）も、その文の語が消えるので倒さない
    static func liveMatchResults(finals: [Span], lives: [LiveSentence]) -> [Int: (indices: [Int], text: String)] {
        var results: [Int: (indices: [Int], text: String)] = [:]
        for (i, indices) in liveMatchIndices(finals: finals, lives: lives) {
            // 対応に入っていない別のライブの文がこの行に食い込むと、その文の語がこの行のL3から消える
            let others = lives.indices.filter { !indices.contains($0) && !isBlank(lives[$0].text) }.map { lives[$0].span }
            guard isLone(finals[i], others: others) else { continue }
            var parts: [String] = []
            var usable = true
            for j in indices {
                let live = lives[j]
                let intrudes = finals.indices.contains {
                    $0 != i && finals[$0].overlap(with: live.span) > neighborOverlapToleranceMS
                }
                if !intrudes {
                    parts.append(live.text.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if let sliced = runsText(of: live, row: i, rows: finals), !sliced.isEmpty {
                    parts.append(sliced)
                } else {
                    usable = false
                }
            }
            if usable { results[i] = (indices, join(parts)) }
        }
        return results
    }

    /// `liveMatchResults`で対応したライブの文をつないだ文（キーは`finals`の添字）
    public static func liveSentences(finals: [Span], lives: [LiveSentence]) -> [Int: String] {
        liveMatchResults(finals: finals, lives: lives).mapValues(\.text)
    }

    /// ライブの文の各runを、ライブの文に重なる確定版（`rows`全体）のうち、重なりが最も長い確定版へ割り当て、
    /// `row`に割り当たったrunをつなぐ。どの確定版にも重ならないrunは捨てる。
    /// `row`でない行に割り当たったrunを`row`へ動かさない（その語は、その行が自分の文として持っている）。
    /// runが無ければnil
    private static func runsText(of live: LiveSentence, row: Int, rows: [Span]) -> String? {
        guard !live.runs.isEmpty, !hasWholeSpanRun(live.runs, in: live.span) else { return nil }
        return assign(live.runs, in: live.span, rows: rows)[row, default: ""]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 発話全体と同じ範囲のrun（時刻が無く、発話の範囲が入っているrun）があるか。あれば、runの時刻で行を決められない
    private static func hasWholeSpanRun(_ runs: [TranscriptRun], in span: Span) -> Bool {
        runs.contains { $0.startMS <= span.start && $0.endMS >= span.end }
    }

    /// 各runを、`liveSpan`に重なる確定版のうち、runに最も重なる確定版へ割り当てる（行ごとの文）。
    /// どの確定版にも重ならない（行と行の隙間にある）runは、その語がどの行の文でもないので、最も近い確定版へ入れる。
    /// `liveSpan`に重ならない確定版へは入れない
    private static func assign(_ runs: [TranscriptRun], in liveSpan: Span, rows: [Span]) -> [Int: String] {
        assignRuns(runs, in: liveSpan, rows: rows).mapValues { $0.map(\.text).joined() }
    }

    /// `assign`の、行ごとのrunのまま版（収録後の一括認識が、2つの句にまたがるDを句ごとに切るのにも使う）。
    /// 各runは、`span`に重なる`rows`のうち、runに最も重なる行へ入る（隙間のrunは最も近い行）。行の中のrunは入力の順
    public static func assignRuns(_ runs: [TranscriptRun], in span: Span, rows: [Span]) -> [Int: [TranscriptRun]] {
        let candidates = rows.indices.filter { rows[$0].overlap(with: span) > 0 }
        var assigned: [Int: [TranscriptRun]] = [:]
        for run in runs {
            let span = Span(start: run.startMS, end: run.endMS)
            var best: (row: Int, overlap: Int64)?
            for row in candidates {
                let overlap = rows[row].overlap(with: span)
                if overlap > (best?.overlap ?? 0) { best = (row, overlap) }
            }
            if best == nil {
                best = candidates.min { distance(rows[$0], span) < distance(rows[$1], span) }.map { ($0, 0) }
            }
            if let best { assigned[best.row, default: []].append(run) }
        }
        return assigned
    }

    /// 行（`row`）に、対応に使うライブの文のほかに食い込むライブの文（`others`）が無いか。
    /// 食い込みが`neighborOverlapToleranceMS`を超える、または短いライブの文（300ms以下）が行の中に収まる
    /// （重なりがそのライブの文の半分以上）時は、その文の語がこの行のL3から消えるので、倒さない。
    /// 重なりが無いライブの文は数えない（長さ0の文が`0 < 0`で全ての行を塞がないため）
    private static func isLone(_ row: Span, others: [Span]) -> Bool {
        others.allSatisfy { other in
            let overlap = row.overlap(with: other)
            return overlap == 0 || (overlap <= neighborOverlapToleranceMS && overlap * 2 < other.duration)
        }
    }

    /// 2つの範囲の間の距離（重なれば0）
    private static func distance(_ a: Span, _ b: Span) -> Int64 {
        max(0, max(a.start, b.start) - min(a.end, b.end))
    }

    /// ライブの1発話。`text`はL1の文、`runs`はそのrun単位の時間範囲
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
    ///   行ごとに独立に倒す。採用された行（`eligible`でない行）はそのまま、その行のrunは他の行へ動かさず捨てる
    /// - `matched`: 1対1・多対1で既に対応した確定版。その規則を優先し、ここには切り出さない
    /// - 各runは、ライブの文に重なる**全ての**確定版のうち、重なりが最も長い確定版へ割り当てる。
    ///   またがる確定版（owner）でも倒してよい確定版でもない行に割り当たったrunは捨てる（隣の行へ動かさない）。
    ///   どの確定版にも重ならないrun（行と行の隙間）は、最も近い確定版へ入れる。
    ///   切り出した文が空になる行は倒さない。runが無いライブの文は使わない。
    ///   発話全体と同じ範囲のrunがあれば、時刻が頼れないので使わない。
    ///   行に`neighborOverlapToleranceMS`を超えて重なる、または重なりが自分の長さの半分以上のライブの文が、
    ///   このライブの文のほかにもある行は倒さない
    ///   （その別のライブの文の分が、この行のL3から消えるため）。切れ端のrunが覆う時間が行の長さの半分に満たない行も倒さない
    ///   （ライブがその行の大半を取りこぼした、またはrunの時刻がずれた）
    public static func liveSlices(
        finals: [Span], lives: [LiveRuns], eligible: Set<Int>, matched: Set<Int>
    ) -> [Int: String] {
        var claimed: [Int: Int] = [:]
        var rows: [Int: [Int]] = [:]
        for (j, live) in lives.enumerated() where !live.runs.isEmpty {
            let owners = finals.indices.filter { finals[$0].belongs(to: live.span) }
            guard owners.count >= 2 else { continue }
            if hasWholeSpanRun(live.runs, in: live.span) { continue }
            rows[j] = owners
            for owner in owners { claimed[owner, default: 0] += 1 }
        }
        var slices: [Int: String] = [:]
        for (j, owners) in rows {
            let assigned = assignRuns(lives[j].runs, in: lives[j].span, rows: finals)
            // 各行を独立に扱う。倒してよい行だけが切れ端を受け取り、採用された行・既に対応した行・2つのライブの文が
            // 取り合う行は触らない（その行のrunは捨てる）
            for owner in owners where eligible.contains(owner) && !matched.contains(owner) && claimed[owner] == 1 {
                let runs = assigned[owner, default: []]
                let text = runs.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                let covered = runs.reduce(Int64(0)) {
                    $0 + finals[owner].overlap(with: Span(start: $1.startMS, end: $1.endMS))
                }
                // 行に重なるライブの文がこの1つだけで、そのrunが行の半分以上を覆う時だけ倒す
                let others = lives.indices.filter { $0 != j }.map { lives[$0].span }
                if !text.isEmpty, isLone(finals[owner], others: others), covered * 2 >= finals[owner].duration { slices[owner] = text }
            }
        }
        return slices
    }

    // MARK: - 記録からの照合

    /// 照合の入力。(device, source)ごとに、取り込み済みの確定版と、ライブの`seg`（`pass`の無いもの）を分ける。
    /// `liveMatches`と`liveSlices(records:eligible:)`が同じ入力を使い、照合の母集団がずれないようにする
    private struct MatchInput {
        struct Group {
            var finals: [Segment] = []
            var lives: [Segment] = []
        }

        var groups: [Group] = []
        /// ライブの`seg`のid → L2の改訂の文（空の文は除く）
        var l2Texts: [UUID: String] = [:]

        init(records: [Record]) {
            struct Key: Hashable {
                var device: String
                var source: Source
            }
            let runs = FinalizedRuns(records: records)
            var grouped: [Key: Group] = [:]
            for case .segment(let segment) in records {
                let key = Key(device: segment.device, source: segment.source)
                if segment.pass == .final {
                    if runs.includes(.segment(segment)) { grouped[key, default: Group()].finals.append(segment) }
                } else if segment.pass == nil {
                    grouped[key, default: Group()].lives.append(segment)
                }
            }
            groups = grouped.values.filter { !$0.finals.isEmpty && !$0.lives.isEmpty }
            for case .revision(let revision) in records where revision.layer == .L2 && !isBlank(revision.text) {
                l2Texts[revision.segment] = revision.text
            }
        }

        /// 壁時計（`start + clockOffsetMS`）の範囲
        static func span(_ segment: Segment) -> Span {
            Span(start: segment.start + segment.clockOffsetMS, end: segment.end + segment.clockOffsetMS)
        }

        func sentence(_ live: Segment) -> LiveSentence {
            let offset = live.clockOffsetMS
            return LiveSentence(
                span: Self.span(live), text: l2Texts[live.id] ?? live.text,
                runs: (live.runs ?? []).map {
                    TranscriptRun(text: $0.text, startMS: $0.startMS + offset, endMS: $0.endMS + offset)
                })
        }
    }

    /// `timed.jsonl`の記録から、取り込み済みの確定版の発話ごとの、対応するライブの文。
    /// 同じdevice・sourceのライブの`seg`と、壁時計で照合する。
    /// ライブの文は、L2の改訂があればその文、無ければL1の文。隣の確定版に食い込む時は`liveMatchResults`の規則
    public static func liveMatches(records: [Record]) -> [UUID: LiveMatch] {
        var matches: [UUID: LiveMatch] = [:]
        let input = MatchInput(records: records)
        for group in input.groups {
            let sentences = group.lives.map(input.sentence)
            let results = liveMatchResults(finals: group.finals.map(MatchInput.span), lives: sentences)
            for (index, result) in results {
                matches[group.finals[index].id] = LiveMatch(
                    text: result.text, segments: result.indices.map { group.lives[$0].id })
            }
        }
        return matches
    }

    /// `timed.jsonl`の記録から、1対多（ライブの1文が複数の確定版にまたがる）の確定版ごとの、切り分けたライブの文。
    /// 照合・割り当ては`liveSlices(finals:lives:eligible:matched:)`と同じ（評価の`batch-L3-live`も同じ関数を使う）。
    /// - Parameter eligible: ライブの文へ倒してよい確定版のid（合成が不採用で、`unavailable`でないもの）
    public static func liveSlices(records: [Record], eligible: Set<UUID>) -> [UUID: String] {
        var slices: [UUID: String] = [:]
        let input = MatchInput(records: records)
        for group in input.groups {
            let finalSpans = group.finals.map(MatchInput.span)
            let sentences = group.lives.map(input.sentence)
            let found = liveSlices(
                finals: finalSpans, lives: sentences.map { LiveRuns(span: $0.span, runs: $0.runs) },
                eligible: Set(group.finals.indices.filter { eligible.contains(group.finals[$0].id) }),
                matched: Set(liveMatchResults(finals: finalSpans, lives: sentences).keys))
            for (index, text) in found { slices[group.finals[index].id] = text }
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
