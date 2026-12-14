@preconcurrency import AVFoundation
import Foundation
import NotetakeCore

/// Watchの小片（AAC / m4a）を、生音声と同じ16kHz mono Float32のsampleへ読み出す
public enum WatchChunkAudio {
    public enum ReadError: Error, Equatable {
        case tooLarge
        case bufferAllocationFailed
    }

    /// 1小片を丸ごと読む。20秒・32kbpsの小片なので、メモリに載せて変換する
    public static func samples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return [] }
        guard file.length <= AVAudioFramePosition(UInt32.max) else { throw ReadError.tooLarge }
        guard
            let raw = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else {
            throw ReadError.bufferAllocationFailed
        }
        try file.read(into: raw)
        let converter = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat())
        let converted = try converter.convert(raw)
        guard let channel = converted.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }
}
