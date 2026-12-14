import Foundation

/// 合成へ渡す用語集の材料を集める。用語は設定の`glossary.json`、話者の名前はownerと、その端末の過去の収録で付けた名前
public enum GlossaryBuilder {
    /// 過去の収録のうち、話者の名前を読む数。名前の付いた収録が古い順に溜まっても、毎回全部を読まないため
    public static let pastSessionLimit = 100

    /// `<directory>/<prefix>.speakers.json`の名前を、新しい収録から集める（prefixは日時なので名前の降順が新しい順）。
    /// 名前の無い話者（「話者1」等の既定名）は含めない。読めないファイルは飛ばす
    public static func pastSpeakerNames(in directory: URL, limit: Int = pastSessionLimit) -> [String] {
        let files =
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?
            .filter { $0.hasSuffix(".speakers.json") }
            .sorted(by: >)
            .prefix(limit) ?? []
        var names: [String] = []
        for file in files {
            guard let speakers = try? SpeakersFile.read(from: directory.appendingPathComponent(file)) else { continue }
            names += speakers.speakers.compactMap(\.name)
        }
        return names
    }

    /// 収録の始めに引く用語集。設定の`glossaryURL`の用語集（無ければ空）に、ownerと`outputDirectory`の過去の話者の名前を足す。
    /// 読めない用語集は空として続け、理由を`onReadFailure`へ渡す（用語集が壊れていても収録は始める）
    public static func load(
        glossaryURL: URL, owner: String, outputDirectory: URL, onReadFailure: (String) -> Void = { _ in }
    ) -> Glossary {
        var base = Glossary()
        if FileManager.default.fileExists(atPath: glossaryURL.path) {
            do {
                base = try Glossary.load(from: glossaryURL)
            } catch {
                onReadFailure("用語集を読めません（\(glossaryURL.path)）: \(error)")
            }
        }
        return assemble(base: base, owner: owner, pastSpeakerNames: pastSpeakerNames(in: outputDirectory))
    }

    /// `base`（設定の用語集）に、ownerと過去の話者の名前を足した用語集。重複と空の名前は除く
    public static func assemble(base: Glossary, owner: String, pastSpeakerNames: [String]) -> Glossary {
        var glossary = base
        glossary.speakerNames = clean(base.speakerNames + [owner] + pastSpeakerNames)
        glossary.terms = clean(base.terms)
        return glossary
    }

    private static func clean(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
