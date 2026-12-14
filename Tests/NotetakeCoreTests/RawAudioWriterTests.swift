import Foundation
import Testing

@testable import NotetakeCore

private func makeDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("raw-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func metaLines(_ directory: URL, source: Source = .mic) throws -> [CaptureMetaLine] {
    try MetaTailReader(url: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source)).readNew()
}

private let device = InputDevice(name: "iPhoneのマイク", uid: "iphone", spatial: true)

@Test func writerAppendsSamplesInTheCaptureFormatAndReturnsTheirFirstSampleNumber() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory.appendingPathComponent("capture"), source: .mic)

    let first = try writer.write(samples: [0.25, 0.5], bufferStartMS: 1_000)
    let second = try writer.write(samples: [0.75], bufferStartMS: 1_000)
    writer.close()

    let pcm = CaptureSessionPaths.pcmURL(sessionDirectory: directory.appendingPathComponent("capture"), source: .mic)
    #expect(first == 0)
    #expect(second == 2)
    #expect(CapturePCM.decode(try Data(contentsOf: pcm)) == [0.25, 0.5, 0.75])
}

@Test func writerPutsAnAnchorOnlyWhereTheWallClockDriftsAndTheDeviceAfterTheFirstSamples() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .mic)
    writer.noteDevice(device)

    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
    // 直前の続きの時刻なのでanchorは増えない
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_001_000)
    // 2秒の欠測の後なので、新しいanchorを付ける
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_004_000)
    writer.close()

    let lines = try metaLines(directory)
    #expect(
        lines == [
            .anchor(CaptureAnchor(sample: 0, ms: 1_000_000)),
            .device(sample: 0, device: device),
            .anchor(CaptureAnchor(sample: 32_000, ms: 1_004_000)),
        ])
    #expect(writer.timeline.ms(atSample: 40_000) == 1_004_500)
    #expect(writer.timeline.device(atSample: 20_000) == device)
}

@Test func writerRecordsDirectionsAndStatesWithoutDisturbingTheSamples() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .mic)
    try writer.write(samples: [0.1, 0.2], bufferStartMS: 5)

    try writer.appendDirection(sample: 0, endSample: 2, direction: Direction(azimuthDeg: 270, confidence: 0.8))
    try writer.appendState(.recording, reason: nil, ms: 6)
    writer.close()

    let lines = try metaLines(directory)
    #expect(lines.contains(.direction(sample: 0, endSample: 2, direction: Direction(azimuthDeg: 270, confidence: 0.8))))
    #expect(lines.contains(.state(sample: 2, ms: 6, state: .recording, reason: nil)))
    #expect(writer.timeline.directions.count == 1)
    #expect(writer.writtenSamples == 2)
}

@Test func reopeningContinuesFromTheEndAndDropsATornTrailingSample() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try RawAudioWriter(directory: directory, source: .mic)
    try first.write(samples: [0.1, 0.2], bufferStartMS: 0)
    first.close()
    let pcm = CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .mic)
    let handle = try FileHandle(forWritingTo: pcm)
    _ = try handle.seekToEnd()
    try handle.write(contentsOf: Data([0x01, 0x02]))
    try handle.close()

    let second = try RawAudioWriter(directory: directory, source: .mic)
    let start = try second.write(samples: [0.3], bufferStartMS: 10)
    second.close()

    #expect(start == 2)
    #expect(CapturePCM.decode(try Data(contentsOf: pcm)) == [0.1, 0.2, 0.3])
}

@Test func rollbackDropsTheSamplesAndMetaLinesWrittenAfterTheCheckpointAndReanchorsTheNextWrite() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .watch)
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
    let checkpoint = try writer.checkpoint()

    // 小片の途中で失敗した、という状況: 先に書けた分だけが残る
    try writer.write(samples: [Float](repeating: 0.2, count: 8_000), bufferStartMS: 2_000_000)
    try writer.rollback(to: checkpoint)

    #expect(writer.writtenSamples == 16_000)
    #expect(writer.timeline.anchors == [CaptureAnchor(sample: 0, ms: 1_000_000)])
    // やり直して書くと、同じ位置から始まり、anchorも付け直される
    let again = try writer.write(samples: [Float](repeating: 0.2, count: 8_000), bufferStartMS: 2_000_000)
    writer.close()

    #expect(again == 16_000)
    let pcm = try Data(contentsOf: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .watch))
    #expect(CapturePCM.decode(pcm).count == 24_000)
    let lines = try metaLines(directory, source: .watch)
    #expect(lines == [.anchor(CaptureAnchor(sample: 0, ms: 1_000_000)), .anchor(CaptureAnchor(sample: 16_000, ms: 2_000_000))])
}

@Test func aCheckpointSavedBeforeACrashRollsBackAReopenedWriter() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = try RawAudioWriter(directory: directory, source: .watch)
    try first.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
    let saved = try first.checkpoint()
    try first.write(samples: [Float](repeating: 0.2, count: 4_000), bufferStartMS: 5_000_000)
    first.close()

    // 書き手が落ちて、開き直す（途中まで書いた分が残っている）
    let reopened = try RawAudioWriter(directory: directory, source: .watch)
    #expect(reopened.writtenSamples == 20_000)
    try reopened.rollback(to: saved)
    reopened.close()

    let pcm = try Data(contentsOf: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .watch))
    #expect(CapturePCM.decode(pcm).count == 16_000)
    #expect(try metaLines(directory, source: .watch) == [.anchor(CaptureAnchor(sample: 0, ms: 1_000_000))])
}

@Test func rollbackToTheCurrentPositionChangesNothing() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .watch)
    try writer.write(samples: [0.1, 0.2], bufferStartMS: 1_000)
    let checkpoint = try writer.checkpoint()
    try writer.rollback(to: checkpoint)
    writer.close()

    let pcm = try Data(contentsOf: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .watch))
    #expect(CapturePCM.decode(pcm) == [0.1, 0.2])
}

@Test func rollbackPastTheDeviceLineWritesTheDeviceAgainWithTheNextBuffer() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .watch)
    writer.noteDevice(device)
    let start = try writer.checkpoint()
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)

    // 最初のまとまりの途中で失敗して先頭へ戻すと、device行ごと消える
    try writer.rollback(to: start)
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
    writer.close()

    #expect(try metaLines(directory, source: .watch).contains(.device(sample: 0, device: device)))
}

@Test func rollbackAfterTheDeviceLineDoesNotWriteTheDeviceAgain() throws {
    let directory = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = try RawAudioWriter(directory: directory, source: .watch)
    writer.noteDevice(device)
    try writer.write(samples: [Float](repeating: 0.1, count: 16_000), bufferStartMS: 1_000_000)
    let checkpoint = try writer.checkpoint()
    try writer.write(samples: [Float](repeating: 0.2, count: 8_000), bufferStartMS: 2_000_000)

    try writer.rollback(to: checkpoint)
    try writer.write(samples: [Float](repeating: 0.2, count: 8_000), bufferStartMS: 2_000_000)
    writer.close()

    let devices = try metaLines(directory, source: .watch).filter { if case .device = $0 { true } else { false } }
    #expect(devices.count == 1)
}
