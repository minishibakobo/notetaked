import XCTest

@testable import NotetakeCore

final class GlossaryBuilderTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func writeSpeakers(_ names: [String?], prefix: String, in directory: URL) throws {
        let speakers = names.enumerated().map { index, name in
            SpeakersFile.Speaker(
                id: "S\(index + 1)", source: .mic, name: name, speechSeconds: 1, excerpt: "", firstStartMS: 0, centroid: [])
        }
        try SpeakersFile(run: 1, speakers: speakers).write(to: SpeakersFile.url(prefix: prefix, directory: directory))
    }

    func testPastSpeakerNamesCollectsOnlyNamedSpeakersNewestSessionsFirst() throws {
        let dir = try directory()
        try writeSpeakers(["田中", nil], prefix: "2026-12-01-100000", in: dir)
        try writeSpeakers(["佐藤"], prefix: "2026-12-10-100000", in: dir)
        try Data("not json".utf8).write(to: SpeakersFile.url(prefix: "2026-12-05-100000", directory: dir))

        XCTAssertEqual(GlossaryBuilder.pastSpeakerNames(in: dir), ["佐藤", "田中"])
    }

    func testPastSpeakerNamesReadsOnlyTheNewestSessionsUpToTheLimit() throws {
        let dir = try directory()
        try writeSpeakers(["古い人"], prefix: "2026-01-01-000000", in: dir)
        try writeSpeakers(["新しい人"], prefix: "2026-12-01-000000", in: dir)

        XCTAssertEqual(GlossaryBuilder.pastSpeakerNames(in: dir, limit: 1), ["新しい人"])
    }

    func testAssembleAddsOwnerAndPastNamesWithoutDuplicatesOrBlanks() {
        let base = Glossary(terms: ["notetaked", " ", "notetaked"], speakerNames: ["手書きの名前"])
        let glossary = GlossaryBuilder.assemble(base: base, owner: "私", pastSpeakerNames: ["田中", "私", "手書きの名前"])

        XCTAssertEqual(glossary.terms, ["notetaked"])
        XCTAssertEqual(glossary.speakerNames, ["手書きの名前", "私", "田中"])
        XCTAssertEqual(glossary.all, ["notetaked", "手書きの名前", "私", "田中"])
    }
}
