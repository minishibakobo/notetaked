import Foundation

/// 画面を介さずにappを操作する命令（`notetaked ctl`が送り、Notetake.appが受ける）。
/// 通知名と命令の文字列だけをここに置く。`DistributedNotificationCenter`はmacOSにしか無く、
/// WatchとiPhoneもCoreをlinkするため、送受信は各側が行う。
public enum AppControlCommand: String, Sendable, CaseIterable {
    case start
    case stop
    case rotate
    case panel

    /// ローカルのDistributed Notificationの名前。URL schemeにしないのは、Webのリンクから収録を始められてしまうため
    public static let notificationName = "io.github.bash0c7.notetake.control"

    /// 通知の`object`から命令を取り出す。`userInfo`を使わないのは、sandbox外のprocess間で落ちることがあるため。
    /// 未知の文字列や`nil`はnilを返す（appは捨ててlogへ1行出す）
    public init?(notificationObject object: Any?) {
        guard let raw = object as? String, let command = AppControlCommand(rawValue: raw) else { return nil }
        self = command
    }
}
