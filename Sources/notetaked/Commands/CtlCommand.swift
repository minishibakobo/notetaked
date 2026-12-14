import ArgumentParser
import Foundation
import NotetakeCore

/// 画面を介さずにNotetake.appを操作する。メニューを押すとappが前面に出てフォーカスを取るため、
/// 収録の操作はローカルのDistributed Notificationで送る
struct Ctl: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ctl",
        abstract: "Control Notetake.app without UI: start | stop | rotate | panel | status"
    )

    enum Action: String, ExpressibleByArgument, CaseIterable {
        case start, stop, rotate, panel, status
    }

    @Argument(help: "start | stop | rotate | panel (send to the app), status (read the state files; the app is not touched)")
    var action: Action

    func run() throws {
        if action == .status {
            let desired = try JSONFile.read(CaptureDesiredState.self, from: CaptureStatePaths.captureDesiredURL)
            let actual = try JSONFile.read(CaptureActualState.self, from: CaptureStatePaths.captureActualURL)
            for line in AppControlStatusReport.lines(desired: desired, actual: actual) {
                print(line)
            }
            return
        }
        guard let command = AppControlCommand(rawValue: action.rawValue) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(AppControlCommand.notificationName), object: command.rawValue, userInfo: nil,
            deliverImmediately: true)
        // 送った直後にprocessが終わると、distnotedへ渡る前に通知が落ちることがあるため、少し待つ
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
    }
}
