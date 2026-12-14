import Foundation
import Testing

@testable import NotetakeCore

private func captureDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("marker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

@Test func theMarkerKeepsTheSpeakerCountUntilItIsCleared() throws {
    let directory = try captureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(RefinalizeMarker.read(captureDirectory: directory) == nil)

    try RefinalizeMarker.write(speakers: 3, captureDirectory: directory)
    #expect(RefinalizeMarker.read(captureDirectory: directory) == RefinalizeMarker(speakers: 3))

    RefinalizeMarker.clear(captureDirectory: directory)
    #expect(RefinalizeMarker.read(captureDirectory: directory) == nil)
}

@Test func anUnreadableMarkerStillCountsAsARequestWithoutASpeakerCount() throws {
    let directory = try captureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try Data("not json".utf8).write(to: RefinalizeMarker.url(captureDirectory: directory))

    #expect(RefinalizeMarker.read(captureDirectory: directory) == RefinalizeMarker(speakers: nil))
}

@Test func theMarkerFileKeepsItsNameAndKey() throws {
    let directory = try captureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    try RefinalizeMarker.write(speakers: 2, captureDirectory: directory)

    let text = try String(contentsOf: directory.appendingPathComponent("refinalize-pending.json"), encoding: .utf8)
    #expect(text.contains("\"speakers\":2"))
}
