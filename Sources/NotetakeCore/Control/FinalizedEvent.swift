import Foundation

/// `finalized` eventの中身。確定処理の取り込み、改名、まとめるのたびに、その時点の話者の一覧を送る
public struct FinalizedEvent: Codable, Sendable, Equatable {
    public var prefix: String
    public var run: Int
    public var speakers: [SpeakerSummary]

    public init(prefix: String, run: Int, speakers: [SpeakerSummary]) {
        self.prefix = prefix
        self.run = run
        self.speakers = speakers
    }
}
