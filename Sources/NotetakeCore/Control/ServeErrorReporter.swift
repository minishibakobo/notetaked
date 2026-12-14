import Foundation

/// keyを持たない、操作の拒否の文言。appは10秒の一時表示として出すので、利用者が読める日本語にする
public enum ServeMessage {
    public static let alreadyRecording = "既に収録中です"
    public static let notRecording = "収録していません"

    public static func invalidCommand(line: String) -> String { "解釈できない指示です: \(line)" }

    public static func alreadyQueued(prefix: String) -> String { "\(prefix)は既に確定の順番待ちです" }
}

/// keyごとの、画面に出す日本語の要約。元の文言（英語の例外の説明など）は詳細として別に持つ
public enum ServeErrorSummary {
    public static func text(forKey key: String) -> String? {
        switch key {
        case "desired": return "取り込みの指示を読み書きできません"
        case "recording.start": return "収録を始められません"
        case "archive.live": return "収録の記録を書けません"
        default:
            if key.hasPrefix("live.") {
                return "\(key.dropFirst("live.".count))のライブの文字起こしが止まっています"
            }
            if key.hasPrefix("final.") {
                return "\(key.dropFirst("final.".count))の確定処理に失敗しています"
            }
            return nil
        }
    }
}

public struct ServeErrorReporter: Sendable {
    private var active = ActiveErrorKeys()

    public init() {}

    public mutating func failed(_ operation: ServeOperation, message: String) -> Event {
        active.fail(operation.errorKey)
        return .error(message, key: operation.errorKey)
    }

    /// エラー中だった操作の成功の時だけ`resolved`を返す。毎回の成功でeventを流さないため
    public mutating func succeeded(_ operation: ServeOperation) -> Event? {
        active.resolve(operation.errorKey) ? .resolved(key: operation.errorKey) : nil
    }
}
