import Foundation
import NotetakeCore
import Testing

@testable import notetaked

@Test func aMissingTimedFileMeansTheRecordingHasNotWrittenItsRecordYetNotAFailedResume() async throws {
    let records = try await ServeResume.records { throw SessionArchiveError.missingTimed("p") }
    #expect(records == nil)
}

@Test func theRecordsOfAnExistingTimedFileAreUsedToResume() async throws {
    let session = SessionRecord(id: "p", started: 1_000, owner: "私")
    let records = try await ServeResume.records { [.session(session)] }
    #expect(records?.count == 1)
}

@Test func otherFailuresToReadTheRecordsStillFailTheResume() async {
    struct Unreadable: Error {}
    await #expect(throws: Unreadable.self) {
        _ = try await ServeResume.records { throw Unreadable() }
    }
}
