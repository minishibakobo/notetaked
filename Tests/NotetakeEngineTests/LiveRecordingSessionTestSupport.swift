import Foundation
import NotetakeCore

@testable import NotetakeEngine

/// iPhone・Watchと同じ、lane 1本の収録を作る（`begin()`は呼び出し側）。収録の記録の書き込み先は収録ごとに新しく作る
func makeSingleLaneSession(
    prefix: String, outputDirectory: URL, captureDirectory: URL, source: Source = .mic, platform: Platform = .ios,
    deviceID: String = "iphone-1", deviceName: String = "テストのiPhone", owner: String = "私",
    glossary: Glossary = Glossary(), priority: FusionQueuePolicy.Priority = .mic, input: InputDevice,
    drainTimeout: Duration = .seconds(5), direction: (@Sendable (Int64, Int64) async -> Direction?)? = nil,
    transcriber: DualLiveRecognizer, fusion: FusionService, archive: SessionArchive = SessionArchive()
) throws -> LiveRecordingSession {
    let lane = try SourceLane(
        configuration: .init(
            source: source, captureDirectory: captureDirectory, inputDevice: input, priority: priority,
            direction: direction),
        transcriber: transcriber)
    return try LiveRecordingSession(
        configuration: .init(
            prefix: prefix, outputDirectory: outputDirectory, sessionInfoDirectory: captureDirectory,
            platform: platform, deviceID: deviceID, deviceName: deviceName, owner: owner, glossary: glossary,
            drainTimeout: drainTimeout),
        lanes: [lane], archive: archive, fusion: fusion)
}
