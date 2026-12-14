import Foundation
import Testing
@testable import NotetakeCore

private func temporaryURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString)/glossary.json")
}

@Test func missingGlossaryStoreHasNoTerms() throws {
    #expect(try GlossaryStore.readTerms(from: temporaryURL()).isEmpty)
}

@Test func writeThenReadKeepsTheTermsAndCreatesTheDirectory() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try GlossaryStore.writeTerms(["notetaked", "FluidAudio"], to: url)
    #expect(try GlossaryStore.readTerms(from: url) == ["notetaked", "FluidAudio"])
}

@Test func writingTermsKeepsOtherKeysSuchAsSpeakerNames() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"speakerNames":["田中"],"terms":["古い語"]}"#.utf8).write(to: url)
    try GlossaryStore.writeTerms(["新しい語"], to: url)
    let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    #expect(object["terms"] as? [String] == ["新しい語"])
    #expect(object["speakerNames"] as? [String] == ["田中"])
}

@Test func corruptGlossaryStoreThrowsInsteadOfBeingOverwrittenAsEmpty() throws {
    let url = temporaryURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("[1, 2".utf8).write(to: url)
    #expect(throws: (any Error).self) { try GlossaryStore.readTerms(from: url) }
}

@Test func linesBecomeTermsWithoutBlanksOrDuplicates() {
    #expect(GlossaryStore.terms(fromLines: " Omarchy \n\nFluidAudio\r\nOmarchy\n  \n") == ["Omarchy", "FluidAudio"])
    #expect(GlossaryStore.lines(from: ["a", "b"]) == "a\nb")
}
