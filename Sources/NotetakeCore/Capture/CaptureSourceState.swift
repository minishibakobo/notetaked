import Foundation

/// 1つのsourceの取り込みの状態
public enum CaptureSourceState: String, Codable, Sendable {
    case recording
    case retrying
    case off
}
