import Foundation

/// 話者の一覧の1行。声の特徴は含めない
public struct SpeakerSummary: Codable, Sendable, Equatable {
    public var id: String
    public var source: Source
    public var name: String?
    public var speechSeconds: Double
    public var excerpt: String

    enum CodingKeys: String, CodingKey {
        case id
        case source
        case name
        case speechSeconds = "speech_seconds"
        case excerpt
    }

    public init(id: String, source: Source, name: String?, speechSeconds: Double, excerpt: String) {
        self.id = id
        self.source = source
        self.name = name
        self.speechSeconds = speechSeconds
        self.excerpt = excerpt
    }

    public init(_ speaker: SpeakersFile.Speaker) {
        self.init(
            id: speaker.id, source: speaker.source, name: speaker.name, speechSeconds: speaker.speechSeconds,
            excerpt: speaker.excerpt)
    }
}
