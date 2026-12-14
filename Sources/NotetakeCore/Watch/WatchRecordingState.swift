import Foundation

public enum WatchRecordingState: String, Codable, Sendable, Equatable {
    case recording, halted, stopped, unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = WatchRecordingState(rawValue: raw) ?? .unknown
    }
}
