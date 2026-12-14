import Foundation

/// 画面を介さずにappを操作する命令（`notetaked ctl`が送り、Notetake.appが受ける）。
/// Coreには命令の解釈と応答の文字列だけを置く。socketの送受信はmacOSのappとnotetaked側が行う
/// （WatchとiPhoneもCoreをlinkするため）。
///
/// 経路をUnix domain socketにしたのは、Distributed Notificationは放送で、sandboxされたappを含む
/// 全processが観測できる（命令も、命令に添えたtokenも盗んで再生できる）ため。URL schemeにしないのは、
/// Webのリンクから収録を始められてしまうため。socketは0600でpeerのuidも確かめるので、同じuserのprocessしか届かない
public enum AppControlCommand: String, Sendable, CaseIterable {
    case start
    case stop
    case rotate
    case panel

    /// 1行の長さの上限（改行を除く）。最長の命令は6byteなので、これを超える入力は命令ではない
    public static let maxLineBytes = 64

    /// socketで受けた1行を解釈する。前後の空白・改行（CRを含む）は無視し、命令は完全一致だけ。
    /// 未知・空・大文字・上限超えは全てnil
    public init?(line: String) {
        guard line.utf8.count <= Self.maxLineBytes else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let command = AppControlCommand(rawValue: trimmed) else { return nil }
        self = command
    }

    /// 捨てた入力をlogへ出すための文字列。長さを切り詰め、ASCIIの印字可能な文字以外は`\u{...}`に逃がし、
    /// 引用符で囲む（改行入りや巨大な文字列でlogを荒らされないため）。
    /// 切り詰めはCharacterでなくunicodeScalarで数える（結合文字の連なりが1 Characterに数えられ、上限を素通りするため）。
    /// `debugDescription`に任せないのは、NEL（U+0085）・U+2028・bidiの制御文字をそのまま出すため
    public static func rejectionLabel(line: String) -> String {
        var label = "\""
        for scalar in line.unicodeScalars.prefix(32) {
            switch scalar {
            case "\"": label += "\\\""
            case "\\": label += "\\\\"
            case " "..."~": label.unicodeScalars.append(scalar)
            default: label += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            }
        }
        return label + "\""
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
}

/// appが命令の1行に返す1行の応答。`notetaked ctl`が読んで表示する
public enum AppControlReply: Sendable, Equatable {
    case ok
    case rejected(reason: String)

    public static let unknownCommand = AppControlReply.rejected(reason: "unknown command")
    public static let lineTooLong = AppControlReply.rejected(reason: "line too long")
    public static let notAllowedNow = AppControlReply.rejected(reason: "not allowed in the current state")

    /// 改行を含まない1行
    public var line: String {
        switch self {
        case .ok: "ok"
        case .rejected(let reason): "rejected: \(reason)"
        }
    }

    /// 応答の1行を解釈する。`ok`か`rejected: <理由>`以外はnil
    public init?(line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "ok" {
            self = .ok
        } else if trimmed.hasPrefix("rejected: ") {
            self = .rejected(reason: String(trimmed.dropFirst("rejected: ".count)))
        } else {
            return nil
        }
    }
}
