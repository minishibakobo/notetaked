import XCTest

@testable import NotetakeCore

final class GlossaryTests: XCTestCase {
    func testAllListsTermsThenSpeakerNamesWithoutDuplicates() {
        let glossary = Glossary(terms: ["SwiftUI", "Kubernetes", "SwiftUI"], speakerNames: ["山田", "Kubernetes"])

        XCTAssertEqual(glossary.all, ["SwiftUI", "Kubernetes", "山田"])
    }

    func testWithSpeakerAppendsANameThatIsNotThereYet() {
        let glossary = Glossary(terms: ["SwiftUI"], speakerNames: ["山田"])

        XCTAssertEqual(glossary.withSpeaker("私").speakerNames, ["山田", "私"])
        XCTAssertEqual(glossary.withSpeaker("私").terms, ["SwiftUI"])
        XCTAssertEqual(glossary.speakerNames, ["山田"], "元の用語集は変えない")
    }

    func testWithSpeakerKeepsTheGlossaryWhenTheNameIsAlreadyThere() {
        let glossary = Glossary(speakerNames: ["山田", "私"])

        XCTAssertEqual(glossary.withSpeaker("私"), glossary)
    }

    func testSaveThenLoadRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let glossary = Glossary(terms: ["ずんだもん"], speakerNames: ["田中"])

        try glossary.save(to: url)

        XCTAssertEqual(try Glossary.load(from: url), glossary)
    }

    func testLoadAcceptsJSONWithOnlyOneKey() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glossary-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"terms":["API"]}"#.utf8).write(to: url)

        XCTAssertEqual(try Glossary.load(from: url), Glossary(terms: ["API"], speakerNames: []))
    }
}
