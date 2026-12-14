import Foundation
import Testing
@testable import NotetakeCore

@Test func appControlCommandReadsTheFourCommandsFromTheNotificationObject() {
    #expect(AppControlCommand(notificationObject: "start") == .start)
    #expect(AppControlCommand(notificationObject: "stop") == .stop)
    #expect(AppControlCommand(notificationObject: "rotate") == .rotate)
    #expect(AppControlCommand(notificationObject: "panel") == .panel)
    #expect(AppControlCommand.allCases.count == 4)
}

@Test func appControlCommandRejectsUnknownOrNonStringObjects() {
    #expect(AppControlCommand(notificationObject: "status") == nil)
    #expect(AppControlCommand(notificationObject: "Start") == nil)
    #expect(AppControlCommand(notificationObject: "") == nil)
    #expect(AppControlCommand(notificationObject: nil) == nil)
    #expect(AppControlCommand(notificationObject: 1) == nil)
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
