import AVFoundation
import Foundation
import NotetakeCore

/// 音声のcallbackで受け取ったbufferの写し。変換と書き込みをcallbackの外で行うため、記録用のqueueへ渡す
struct CapturedChunk: Sendable {
    let sampleRate: Double
    let channelCount: Int
    /// trueならframeごとにchannelが並び、falseならchannelごとのsample列を順に連結している
    let interleaved: Bool
    let samples: [Float]
    let receivedAt: Date

    var frameCount: Int { samples.count / channelCount }

    init(sampleRate: Double, channelCount: Int, interleaved: Bool, samples: [Float], receivedAt: Date) {
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.interleaved = interleaved
        self.samples = samples
        self.receivedAt = receivedAt
    }

    /// Float32でないformatと空のbufferはnil
    init?(buffer: AVAudioPCMBuffer, receivedAt: Date) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return nil }
        let interleaved = buffer.format.isInterleaved
        var copied: [Float] = []
        copied.reserveCapacity(frames * channels)
        if interleaved {
            copied.append(contentsOf: UnsafeBufferPointer(start: data[0], count: frames * channels))
        } else {
            for channel in 0..<channels {
                copied.append(contentsOf: UnsafeBufferPointer(start: data[channel], count: frames))
            }
        }
        self.init(
            sampleRate: buffer.format.sampleRate, channelCount: channels, interleaved: interleaved,
            samples: copied, receivedAt: receivedAt)
    }

    /// channelの平均をとってmonoにする
    func mono() -> [Float] {
        guard channelCount > 1 else { return samples }
        let frames = frameCount
        let scale = 1 / Float(channelCount)
        var mono = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channelCount {
                sum += interleaved ? samples[frame * channelCount + channel] : samples[channel * frames + frame]
            }
            mono[frame] = sum * scale
        }
        return mono
    }
}
