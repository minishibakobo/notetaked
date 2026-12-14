import Foundation
import Testing
@testable import NotetakeCore

@Test func appControlCommandReadsTheFourCommands() {
    for command in AppControlCommand.allCases {
        #expect(AppControlCommand(line: command.rawValue) == command)
    }
    #expect(AppControlCommand.allCases.count == 4)
}

@Test func appControlCommandIgnoresSurroundingWhitespaceAndLineEndings() {
    #expect(AppControlCommand(line: "start\n") == .start)
    #expect(AppControlCommand(line: "start\r\n") == .start)
    #expect(AppControlCommand(line: "  stop \t") == .stop)
    #expect(AppControlCommand(line: "rotate\r") == .rotate)
}

@Test func appControlCommandRejectsUnknownEmptyOrNonExactLines() {
    #expect(AppControlCommand(line: "status") == nil)
    #expect(AppControlCommand(line: "Start") == nil)
    #expect(AppControlCommand(line: "START") == nil)
    #expect(AppControlCommand(line: "") == nil)
    #expect(AppControlCommand(line: " \r\n") == nil)
    #expect(AppControlCommand(line: "start stop") == nil)
    #expect(AppControlCommand(line: "start\nstop") == nil)
    #expect(AppControlCommand(line: "start:token") == nil)
    #expect(AppControlCommand(line: "star") == nil)
}

@Test func appControlCommandRejectsAnOversizedLineEvenIfItTrimsToACommand() {
    let atLimit = "start" + String(repeating: " ", count: AppControlCommand.maxLineBytes - 5)
    #expect(AppControlCommand(line: atLimit) == .start)
    #expect(AppControlCommand(line: atLimit + " ") == nil)
    #expect(AppControlCommand(line: String(repeating: "a", count: 10_000)) == nil)
}

@Test func appControlRejectionLabelQuotesAndTruncates() {
    #expect(AppControlCommand.rejectionLabel(line: "bogus") == "\"bogus\"")
    let noisy = String(repeating: "a", count: 100) + "\nfake line"
    let label = AppControlCommand.rejectionLabel(line: noisy)
    #expect(label == "\"" + String(repeating: "a", count: 32) + "\"")
    #expect(!label.contains("\n"))
    #expect(AppControlCommand.rejectionLabel(line: "x\ny") == "\"x\\u{A}y\"")
}

@Test func appControlRejectionLabelEscapesEverythingButPrintableASCII() {
    #expect(AppControlCommand.rejectionLabel(line: "a\u{85}b") == "\"a\\u{85}b\"")
    #expect(AppControlCommand.rejectionLabel(line: "a\u{2028}b\u{2029}") == "\"a\\u{2028}b\\u{2029}\"")
    #expect(AppControlCommand.rejectionLabel(line: "a\u{202E}b") == "\"a\\u{202E}b\"")
    #expect(AppControlCommand.rejectionLabel(line: "\u{1B}[31m\u{7F}") == "\"\\u{1B}[31m\\u{7F}\"")
    #expect(AppControlCommand.rejectionLabel(line: "日本語") == "\"\\u{65E5}\\u{672C}\\u{8A9E}\"")
    #expect(AppControlCommand.rejectionLabel(line: "say \"hi\" \\") == "\"say \\\"hi\\\" \\\\\"")
    let label = AppControlCommand.rejectionLabel(line: "\u{202E}\u{85}\u{2028}x")
    #expect(label.unicodeScalars.allSatisfy { (" "..."~").contains($0) })
}

@Test func appControlRejectionLabelCapsACombiningMarkRunThatIsOneCharacter() {
    let run = "a" + String(repeating: "\u{0301}", count: 100_000)
    #expect(run.count == 1)
    let label = AppControlCommand.rejectionLabel(line: run)
    #expect(label.utf8.count < 300)
}

@Test func appControlReplyIsOneLineAndReadsBack() {
    #expect(AppControlReply.ok.line == "ok")
    #expect(AppControlReply.unknownCommand.line == "rejected: unknown command")
    #expect(AppControlReply.lineTooLong.line == "rejected: line too long")
    #expect(AppControlReply.notAllowedNow.line == "rejected: not allowed in the current state")
    for reply in [AppControlReply.ok, .unknownCommand, .lineTooLong, .notAllowedNow] {
        #expect(!reply.line.contains("\n"))
        #expect(AppControlReply(line: reply.line + "\n") == reply)
    }
    #expect(AppControlReply(line: "") == nil)
    #expect(AppControlReply(line: "okay") == nil)
    #expect(AppControlReply(line: "rejected:") == nil)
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
