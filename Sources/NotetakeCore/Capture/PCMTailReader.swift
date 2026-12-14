import Foundation

/// capture-daemonが追記し続ける`.pcm`を読み進める。書きかけの端数byteは読まずに次回へ回す
public final class PCMTailReader {
    public let url: URL
    /// 次に返すsampleの番号
    public private(set) var nextSample: Int64
    private var handle: FileHandle?

    public init(url: URL, startSample: Int64) {
        self.url = url
        self.nextSample = startSample
    }

    deinit {
        try? handle?.close()
    }

    /// いまファイルにある完全なsampleの数。ファイルが無ければ0
    public static func sampleCount(of url: URL) -> Int64 {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return 0
        }
        return size.int64Value / Int64(CapturePCM.bytesPerSample)
    }

    /// 前回の続きから、書き終わったsampleを最大`maxSamples`個返す。ファイルがまだ無ければ空
    public func readNew(maxSamples: Int = 160_000) throws -> [Float] {
        if handle == nil {
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            handle = try FileHandle(forReadingFrom: url)
        }
        guard let handle else { return [] }
        try handle.seek(toOffset: UInt64(nextSample) * UInt64(CapturePCM.bytesPerSample))
        guard let data = try handle.read(upToCount: maxSamples * CapturePCM.bytesPerSample) else { return [] }
        let samples = CapturePCM.decode(data)
        nextSample += Int64(samples.count)
        return samples
    }

    /// `range`のsampleを読む。ファイルの終わりを超える分は返さない
    public static func samples(in range: Range<Int64>, of url: URL) throws -> [Float] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound) * UInt64(CapturePCM.bytesPerSample))
        let data = try handle.read(upToCount: Int(range.count) * CapturePCM.bytesPerSample) ?? Data()
        return CapturePCM.decode(data)
    }
}
