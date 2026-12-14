import Foundation

/// `notetaked finalize`が生音声ディレクトリへ書く`finalize.json`。時刻は壁時計のepoch ms
public struct FinalizeResult: Codable, Equatable, Sendable {
    public var run: Int
    public var sources: [FinalizeSourceResult]

    public init(run: Int, sources: [FinalizeSourceResult]) {
        self.run = run
        self.sources = sources
    }
}

public struct FinalizeSourceResult: Codable, Equatable, Sendable {
    public var source: Source
    public var utterances: [FinalizeUtterance]
    public var speakers: [FinalizeSpeaker]

    public init(source: Source, utterances: [FinalizeUtterance], speakers: [FinalizeSpeaker]) {
        self.source = source
        self.utterances = utterances
        self.speakers = speakers
    }
}
