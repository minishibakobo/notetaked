import Foundation

/// オフライン話者分離が出した、1人の話者が話している区間（音声の先頭からのms）
public struct SpeakerTurn: Equatable, Sendable {
    public var speaker: String
    public var startMS: Int64
    public var endMS: Int64

    public init(speaker: String, startMS: Int64, endMS: Int64) {
        self.speaker = speaker
        self.startMS = startMS
        self.endMS = endMS
    }
}
