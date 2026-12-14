import Foundation

/// `notetaked ctl status`の出力。appに触れず、状態ファイル（desired / actual）だけから作る
public enum AppControlStatusReport {
    public static func lines(desired: CaptureDesiredState?, actual: CaptureActualState?) -> [String] {
        guard let recording = desired?.recording else {
            if let leftover = actual?.prefix {
                return ["停止中（capture-daemonはまだ\(leftover)を書いている）"]
            }
            return ["停止中"]
        }
        let header = "収録中 \(recording.prefix)"
        guard let actual else {
            return [header, "capture-daemonの実状態がまだ無い"]
        }
        let sourceLines = actual.sources.map { status in
            CaptureStatusLabel.text(
                for: CaptureStatus(
                    source: status.source, state: status.state, reason: status.reason, lastError: status.lastError))
        }
        return [header] + sourceLines
    }
}
