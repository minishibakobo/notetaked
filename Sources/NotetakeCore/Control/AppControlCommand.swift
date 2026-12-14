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

    /// 通知の`object`へ載せる文字列`<命令>:<token>`。`userInfo`を使わないのは、sandbox外のprocess間で落ちることがあるため。
    /// tokenを付けるのは、sandboxされたappもDistributed Notificationは送れるが、Notetake.appのApplication Supportは
    /// 読めないため。tokenの無い送り手を締め出せる。同じuserのsandbox外のprocessは読めるので防げないが、
    /// それはアクセシビリティでメニューを押せるのと同じ範囲として受け入れる
    public func message(token: String) -> String {
        "\(rawValue):\(token)"
    }

    /// `<命令>:<token>`を解釈する。tokenが違う・無い、命令が未知、文字列でない、は全てnil。
    /// 最初の`:`で分けるので、tokenに`:`が混じる文字列は（tokenが16進のため）一致せずnilになる
    public init?(message: String?, token: String) {
        guard let message, let separator = message.firstIndex(of: ":") else { return nil }
        let rawCommand = String(message[..<separator])
        let givenToken = String(message[message.index(after: separator)...])
        guard Self.constantTimeEquals(givenToken, token), let command = AppControlCommand(rawValue: rawCommand) else {
            return nil
        }
        self = command
    }

    /// 捨てた入力をlogへ出すための文字列。tokenを含めないよう`:`より前の命令の部分だけを、
    /// 長さを切り詰め引用符とエスケープを付けて返す（改行入りや巨大な文字列でlogを荒らされないため）
    public static func rejectionLabel(message: String?) -> String {
        guard let message else { return "(文字列でない)" }
        let commandPart = message.prefix(while: { $0 != ":" })
        return String(commandPart.prefix(32)).debugDescription
    }

    /// メニューの項目と同じ有効無効の条件
    public func isAccepted(by controls: RecordingControls) -> Bool {
        switch self {
        case .start: controls.canStart
        case .stop: controls.canStop
        case .rotate: controls.canRotate
        case .panel: true
        }
    }

    /// tokenの一致を、どこで食い違ったかが時間に出ないよう全byteを見て比べる。長さはsecretでないので先に比べる
    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}
