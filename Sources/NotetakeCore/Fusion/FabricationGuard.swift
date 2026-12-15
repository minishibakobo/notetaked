import Foundation

/// 合成の出力が、候補に無い内容を足していないかの検査。
public enum FabricationGuard {
    private static let gramLength = 3

    /// 出力が、候補（各textとalternatives）の部分文字列の並びで覆えればtrue（別の候補への切り替えは4文字以上重ねる）。
    /// 用語集の語はこの規則の根拠に使わない（候補に音の無い語だけで出力が埋まる作りすぎを通さないため）。
    /// 通らなくても、どれか1つの候補との文字単位の差分が「用語集の語への置き換え」だけなら通す
    /// （固有名詞の聞き違いを直すため）。用語集の語を無関係な場所に差し込む作りすぎは、
    /// 置き換える相手が無い純粋な挿入になるので通さない。置き換えの元にする候補は、長さがSの70%以上のものに限る。
    /// どちらの規則でも、数字の列は候補に同じ形で在るものだけ、長さは最長の候補textの1.3倍までを許す。
    /// さらに、話した内容が消えていないこと（削りすぎ検査）を追加の条件にする。出力が、どれか1つの候補（SまたはDのtext）を、
    /// 用語集の置換で説明できない削除をほぼせずに保っていなければ通さない（`isTrimmedTooMuch`）。
    public static func accepts(output: String, candidates: [FusionCandidate], glossary: [String]) -> Bool {
        let normalizedOutput = normalize(output)
        guard !normalizedOutput.isEmpty else { return false }
        guard passesFabricationRules(normalizedOutput, output: output, candidates: candidates, glossary: glossary)
        else { return false }
        let glossaryTerms = glossary.map(normalize).filter { !$0.isEmpty }
        let texts = candidates.map { normalize($0.text) }.filter { !$0.isEmpty }
        return texts.contains { keepsNearlyAll(of: $0, in: normalizedOutput, glossary: glossaryTerms) }
    }

    /// 作りすぎ検査（候補に無い内容を足していないか）
    private static func passesFabricationRules(
        _ normalizedOutput: String, output: String, candidates: [FusionCandidate], glossary: [String]
    ) -> Bool {
        let texts = candidates.map { normalize($0.text) }
        let candidateTexts = candidates.flatMap { [$0.text] + $0.alternatives }.map(normalize).filter { !$0.isEmpty }
        // 長い入力はLCSの表が大きくなるので、検査せずL1に倒す。
        guard normalizedOutput.count <= maxCharacters, candidateTexts.allSatisfy({ $0.count <= maxCharacters })
        else { return false }

        let longestText = texts.map(\.count).max() ?? 0
        guard normalizedOutput.count * 10 <= longestText * maxOutputTenths else { return false }
        guard numbersAreGrounded(output, candidates: candidates) else { return false }

        let floorBase = lengthFloorBase(candidates)
        let keepsEnoughContent = normalizedOutput.count * 100 >= floorBase * minOutputPercent
        if keepsEnoughContent, coveredBySplices(normalizedOutput, sources: candidateTexts) { return true }

        let glossaryTerms = glossary.map(normalize).filter { !$0.isEmpty }
        guard !glossaryTerms.isEmpty else { return false }
        // 前半だけのような短い候補を置き換えの元にすると、通常の経路の下限を迂回して後半が落ちる。
        // Sは自身が基準なので、Sの置き換えで出力が短くなる正しい直しはこれまでどおり通る。
        return candidateTexts.contains {
            $0.count * 100 >= floorBase * minOutputPercent
                && isGlossaryReplacement(of: $0, by: normalizedOutput, glossary: glossaryTerms)
        }
    }

    private static let maxCharacters = 2_000

    // 削りすぎ検査: 用語集の置換で説明できない削除の上限（候補の何%か）と、割合に関わらず常に許す文字数。
    // 常に許すのは、短い文の句読点まわりや「えー」1つを落とせるようにするため。
    private static let maxUnexplainedDeletionPercent = 10
    private static let alwaysAllowedDeletion = 2

    /// `candidate`から、用語集の語への置換と組にならない削除が、上限を超えずに`output`が残っているか。
    /// 長い塊の途中の文や末尾が消える出力（要約・省略）を通さない
    private static func keepsNearlyAll(of candidate: String, in output: String, glossary: [String]) -> Bool {
        var unexplained = 0
        for hunk in diffHunks(Array(candidate), Array(output)) where !hunk.deleted.isEmpty {
            if !hunk.inserted.isEmpty, glossary.contains(String(hunk.inserted)) { continue }
            unexplained += hunk.deleted.count
        }
        return unexplained <= max(alwaysAllowedDeletion, candidate.count * maxUnexplainedDeletionPercent / 100)
    }

    // 出力の長さの上限（最長の候補textの何/10倍か）。継ぎはぎで長くなった出力を通さない。
    private static let maxOutputTenths = 13

    // 話した語が消える出力を、3-gramが候補に含まれるだけで通さないための下限。
    private static let minOutputPercent = 70

    /// 時刻の正はSなので、下限の基準はSのtext（無ければ最短の候補text）。
    private static func lengthFloorBase(_ candidates: [FusionCandidate]) -> Int {
        let speech = candidates.filter { $0.engine == .speech }.map { normalize($0.text).count }.filter { $0 > 0 }
        if let shortest = speech.min() { return shortest }
        return candidates.map { normalize($0.text).count }.filter { $0 > 0 }.min() ?? 0
    }

    // 隣り合う部分が同じ候補文字列から来る時・別の候補文字列から来る時の、出力上の重なりの下限。
    // 同じ候補なら3文字の窓が連なる程度（2）、別の候補なら両方に共通する4文字以上の区間で切り替える。
    private static let minOverlapSameSource = 2
    private static let minOverlapOtherSource = 4

    /// 出力を、候補文字列の部分文字列の並びで覆えるか。別の候補へ切り替える所は4文字以上重ねる
    /// （3-gramを候補ごとに見るだけだと、同じ長さの肯定と否定の候補が別々のn-gramから継げてしまうため）。
    private static func coveredBySplices(_ normalizedOutput: String, sources: [String]) -> Bool {
        let output = Array(normalizedOutput)
        guard output.count >= gramLength else {
            return sources.contains { $0.contains(normalizedOutput) }
        }
        let distinct = Array(Set(sources)).map { Array($0) }
        let longest = distinct.map { longestMatchLengths(of: output, in: $0) }
        // 開始位置の昇順に見て、候補ごとに「そこまで覆えた最も遠い終わり」だけ持つ（遠いほど次へ継ぎやすい）。
        var reach = [Int](repeating: -1, count: distinct.count)
        for start in 0..<output.count {
            var updates: [(source: Int, end: Int)] = []
            for source in distinct.indices {
                let length = longest[source][start]
                guard length > 0 else { continue }
                let end = start + length
                let connected = start == 0 || reach.indices.contains { previous in
                    let overlap = min(reach[previous], end) - start
                    let needed = previous == source ? minOverlapSameSource : minOverlapOtherSource
                    return reach[previous] >= 0 && overlap >= needed
                }
                if connected, end > reach[source] { updates.append((source, end)) }
            }
            for update in updates { reach[update.source] = max(reach[update.source], update.end) }
        }
        return reach.contains(output.count)
    }

    /// 出力の各位置から始まる、sourceの部分文字列になる最長の長さ。
    private static func longestMatchLengths(of output: [Character], in source: [Character]) -> [Int] {
        let width = source.count + 1
        var table = [UInt16](repeating: 0, count: (output.count + 1) * width)
        var longest = [Int](repeating: 0, count: output.count)
        for i in stride(from: output.count - 1, through: 0, by: -1) {
            for j in stride(from: source.count - 1, through: 0, by: -1) where output[i] == source[j] {
                let length = table[(i + 1) * width + j + 1] + 1
                table[i * width + j] = length
                longest[i] = max(longest[i], Int(length))
            }
        }
        return longest
    }

    // 符号つきの数字列。記号を消す正規化の前に取り出す（`-5`と`5`を別物として扱うため）。
    private static func numbers(in text: String) -> Set<String> {
        // Regexはconcurrency-safeでないので、static保持せず都度作る。
        let pattern = /(?:マイナス|[-−])?[0-9]+(?:\.[0-9]+)?/
        let folded = text.precomposedStringWithCompatibilityMapping.replacingOccurrences(of: ",", with: "")
        return Set(folded.matches(of: pattern).map {
            String($0.output).replacingOccurrences(of: "マイナス", with: "-").replacingOccurrences(of: "−", with: "-")
        })
    }

    private static func numbersAreGrounded(_ output: String, candidates: [FusionCandidate]) -> Bool {
        let known = candidates.reduce(into: Set<String>()) { known, candidate in
            for text in [candidate.text] + candidate.alternatives { known.formUnion(numbers(in: text)) }
        }
        return numbers(in: output).isSubset(of: known)
    }

    // 置き換えた塊の長さの比と、置き換えずに削った量の上限。
    private static let maxReplacementRatio = 3
    private static let maxPlainDeletionPercent = 20
    // 差分で残る（一致する）文字が候補に占める下限。短い発話を丸ごと用語集の語にさせない。
    private static let minKeptPercent = 30
    private static let minKeptCharacters = 2

    private static func isGlossaryReplacement(of candidate: String, by output: String, glossary: [String]) -> Bool {
        let original = Array(candidate)
        let edited = Array(output)
        var plainDeleted = 0
        var replacedDeleted = 0
        for hunk in diffHunks(original, edited) {
            if hunk.inserted.isEmpty {
                plainDeleted += hunk.deleted.count
                continue
            }
            // 聞き違いの固有名詞は読み（かな）か英数字のまま出る。漢字の語を別の語にすり替えさせない。
            guard glossary.contains(String(hunk.inserted)),
                  !hunk.deleted.isEmpty,
                  hunk.deleted.allSatisfy(isReadingCharacter),
                  hunk.deleted.count * maxReplacementRatio >= hunk.inserted.count,
                  hunk.deleted.count <= hunk.inserted.count * maxReplacementRatio
            else { return false }
            replacedDeleted += hunk.deleted.count
        }
        guard plainDeleted * 100 <= original.count * maxPlainDeletionPercent else { return false }
        // 発話全体が固有名詞1語だけの時は、残る文字が無いので通さない（フィラーが名前に化ける害の方が大きい）。
        let kept = original.count - plainDeleted - replacedDeleted
        return kept >= minKeptCharacters && kept * 100 >= original.count * minKeptPercent
    }

    private static func isReadingCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39,
                 0x61...0x7A:
                return true
            default:
                return false
            }
        }
    }

    private struct Hunk {
        var deleted: [Character] = []
        var inserted: [Character] = []
    }

    /// 最長共通部分列で揃え、一致の間にある削除側と挿入側の塊の組を返す。
    private static func diffHunks(_ a: [Character], _ b: [Character]) -> [Hunk] {
        let width = b.count + 1
        // 平坦な配列。入力は2000文字までなのでUInt16で足りる。
        var lcs = [UInt16](repeating: 0, count: (a.count + 1) * width)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i * width + j] = a[i] == b[j]
                    ? lcs[(i + 1) * width + j + 1] + 1
                    : max(lcs[(i + 1) * width + j], lcs[i * width + j + 1])
            }
        }
        var hunks: [Hunk] = []
        var current = Hunk()
        func flush() {
            if !current.deleted.isEmpty || !current.inserted.isEmpty { hunks.append(current) }
            current = Hunk()
        }
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] {
                flush()
                i += 1
                j += 1
            } else if j == b.count || (i < a.count && lcs[(i + 1) * width + j] >= lcs[i * width + j + 1]) {
                current.deleted.append(a[i])
                i += 1
            } else {
                current.inserted.append(b[j])
                j += 1
            }
        }
        flush()
        return hunks
    }

    static func normalize(_ text: String) -> String {
        let dropped = CharacterSet.punctuationCharacters
            .union(.symbols)
            .union(.whitespacesAndNewlines)
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        return String(String.UnicodeScalarView(folded.unicodeScalars.filter { !dropped.contains($0) }))
    }
}
