import Foundation
import Testing
@testable import NotetakeCore

private let token = "0123456789abcdef"

@Test func appControlCommandReadsTheFourCommandsWithTheRightToken() {
    for command in AppControlCommand.allCases {
        #expect(AppControlCommand(message: command.message(token: token), token: token) == command)
    }
    #expect(AppControlCommand.allCases.count == 4)
    #expect(AppControlCommand.start.message(token: token) == "start:0123456789abcdef")
}

@Test func appControlCommandRejectsAWrongOrMissingToken() {
    #expect(AppControlCommand(message: "start:fedcba9876543210", token: token) == nil)
    #expect(AppControlCommand(message: "start:0123456789abcde", token: token) == nil)
    #expect(AppControlCommand(message: "start:0123456789abcdef0", token: token) == nil)
    #expect(AppControlCommand(message: "start:", token: token) == nil)
    #expect(AppControlCommand(message: "start", token: token) == nil)
}

@Test func appControlCommandRejectsUnknownEmptyOrMissingMessages() {
    #expect(AppControlCommand(message: "status:\(token)", token: token) == nil)
    #expect(AppControlCommand(message: "Start:\(token)", token: token) == nil)
    #expect(AppControlCommand(message: ":\(token)", token: token) == nil)
    #expect(AppControlCommand(message: "", token: token) == nil)
    #expect(AppControlCommand(message: nil, token: token) == nil)
}

@Test func appControlCommandRejectsExtraColons() {
    #expect(AppControlCommand(message: "start:\(token):x", token: token) == nil)
    #expect(AppControlCommand(message: "start::\(token)", token: token) == nil)
    #expect(AppControlCommand(message: "start:x:\(token)", token: token) == nil)
}

@Test func appControlRejectionLabelQuotesTruncatesAndNeverIncludesTheToken() {
    #expect(AppControlCommand.rejectionLabel(message: "bogus:\(token)") == "\"bogus\"")
    #expect(AppControlCommand.rejectionLabel(message: nil) == "(文字列でない)")
    let noisy = String(repeating: "a", count: 100) + "\nfake line:\(token)"
    let label = AppControlCommand.rejectionLabel(message: noisy)
    #expect(label == "\"" + String(repeating: "a", count: 32) + "\"")
    #expect(!label.contains("\n"))
    #expect(!AppControlCommand.rejectionLabel(message: "x\ny:\(token)").contains(token))
    #expect(AppControlCommand.rejectionLabel(message: "x\ny:\(token)") == "\"x\\ny\"")
}

@Test func appControlCommandsFollowTheMenuEnableConditions() {
    func controls(isRecording: Bool, hasOutputDirectory: Bool = true) -> RecordingControls {
        RecordingControls(
            isRecording: isRecording, hasOutputDirectory: hasOutputDirectory, isPolishing: false,
            lastFinishedPrefix: nil, finalizeStates: [:])
    }
    let idle = controls(isRecording: false)
    #expect(AppControlCommand.start.isAccepted(by: idle))
    #expect(!AppControlCommand.stop.isAccepted(by: idle))
    #expect(!AppControlCommand.rotate.isAccepted(by: idle))
    let recording = controls(isRecording: true)
    #expect(!AppControlCommand.start.isAccepted(by: recording))
    #expect(AppControlCommand.stop.isAccepted(by: recording))
    #expect(AppControlCommand.rotate.isAccepted(by: recording))
    #expect(!AppControlCommand.start.isAccepted(by: controls(isRecording: false, hasOutputDirectory: false)))
    #expect(AppControlCommand.panel.isAccepted(by: idle))
    #expect(AppControlCommand.panel.isAccepted(by: recording))
}

@Test func appControlTokenIs64HexCharactersAndDiffersEachTime() throws {
    let first = try AppControlToken.generate()
    let second = try AppControlToken.generate()
    #expect(first.count == 64)
    #expect(first.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    #expect(first != second)
}

@Test func appControlTokenFileIsWrittenWithOwnerOnlyPermissionsAndReadBack() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("control-token-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("control.token")
    #expect(AppControlToken.read(from: url) == nil)
    try AppControlToken.write("abc123", to: url)
    #expect(AppControlToken.read(from: url) == "abc123")
    let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    #expect(permissions == 0o600)
    try AppControlToken.write("def456", to: url)
    #expect(AppControlToken.read(from: url) == "def456")
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["control.token"])
    AppControlToken.remove(at: url)
    #expect(AppControlToken.read(from: url) == nil)
}

@Test func appControlStatusReportSaysStoppedWhenNothingIsDesired() {
    #expect(AppControlStatusReport.lines(desired: nil, actual: nil) == ["停止中"])
    #expect(AppControlStatusReport.lines(desired: .stopped, actual: nil) == ["停止中"])
}

@Test func appControlStatusReportNotesTheDaemonStillWritingAfterStop() {
    let actual = CaptureActualState(pid: 1, prefix: "20261214-100000", sources: [], updated: 0)
    #expect(
        AppControlStatusReport.lines(desired: .stopped, actual: actual)
            == ["停止中（capture-daemonはまだ20261214-100000を書いている）"])
}

@Test func appControlStatusReportListsEachSourceWhileRecording() {
    let desired = CaptureDesiredState(
        recording: .init(prefix: "20261214-100000", directory: "/tmp/x"), sources: [.mic, .system], pinnedInputUID: nil)
    let actual = CaptureActualState(
        pid: 1, prefix: "20261214-100000",
        sources: [
            .init(source: .mic, state: .recording),
            .init(source: .system, state: .retrying, reason: "stopped"),
        ], updated: 0)
    #expect(
        AppControlStatusReport.lines(desired: desired, actual: actual)
            == ["収録中 20261214-100000", "マイク: 取り込み中", "system音声: 再開待ち（stopped）"])
}

@Test func appControlStatusReportSaysWhenTheActualStateIsMissingWhileRecording() {
    let desired = CaptureDesiredState(
        recording: .init(prefix: "p", directory: "/tmp/x"), sources: [.mic], pinnedInputUID: nil)
    #expect(AppControlStatusReport.lines(desired: desired, actual: nil) == ["収録中 p", "capture-daemonの実状態がまだ無い"])
}
