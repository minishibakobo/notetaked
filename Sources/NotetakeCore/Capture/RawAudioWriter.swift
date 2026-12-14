import Foundation

/// 1つのsourceの生音声（`<source>.pcm`と`<source>.meta.jsonl`）を、Macのcapture-daemonと同じ形式で書く。
/// iPhoneのように、取り込んだ端末の中で文字起こしと書き込みを1つのactorが直列に行う側が使う（スレッド安全ではない）。
/// sampleを書いてから、そのanchorとdeviceの行を書く。間で落ちても、書いていないsampleを指すanchorが残って
/// 再起動後の時刻を誤らせることが無い
public final class RawAudioWriter {
    private let pcm: FileHandle
    private let meta: FileHandle
    private let directory: URL
    private let source: Source
    private var anchorClock = AnchorClock()
    private var pendingDevice: InputDevice?
    /// 最後に伝えられた入力機器。`rollback`が機器の行ごと戻した時に、書き直すため
    private var lastNotedDevice: InputDevice?

    /// 次に書くsampleの番号（ここまでに書いたsample数）
    public private(set) var writtenSamples: Int64
    /// これまでに書いたmetaの行を反映した時刻対応。ライブの発話の壁時計を求めるのに使う
    public private(set) var timeline = CaptureTimeline()

    /// `directory`を作り、`<source>.pcm`と`.meta.jsonl`を追記用に開く。既にあれば末尾へ追記する
    public init(directory: URL, source: Source) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pcmURL = CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: source)
        let metaURL = CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source)
        // pcmは改行で終わる形式ではないので、metaと違って末尾を改行で閉じる`TimedFile`は使わない
        if !FileManager.default.fileExists(atPath: pcmURL.path) {
            guard FileManager.default.createFile(atPath: pcmURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let pcm = try FileHandle(forUpdating: pcmURL)
        let meta: FileHandle
        do {
            meta = try TimedFile.openForAppend(at: metaURL)
        } catch {
            try? pcm.close()
            throw error
        }
        do {
            // 前のprocessが書きかけで終わっていても、追記がsampleの境目から始まるようにする
            let end = try pcm.seekToEnd()
            let aligned = end - end % UInt64(CapturePCM.bytesPerSample)
            if aligned != end { try pcm.truncate(atOffset: aligned) }
            writtenSamples = Int64(aligned) / Int64(CapturePCM.bytesPerSample)
        } catch {
            try? pcm.close()
            try? meta.close()
            throw error
        }
        self.pcm = pcm
        self.meta = meta
        self.directory = directory
        self.source = source
    }

    deinit {
        try? pcm.close()
        try? meta.close()
    }

    /// 入力機器の変更を伝える。次の`write`の後にdevice行を書く
    public func noteDevice(_ device: InputDevice) {
        pendingDevice = device
        lastNotedDevice = device
    }

    /// 16kHz monoのsampleを書き、先頭sampleの番号を返す。`bufferStartMS`はそのbufferの先頭の壁時計（epoch ms）。
    /// 書けなければ、ファイルの端をsampleの境目へ戻して投げる（以後のsample番号がファイルの位置とずれないように）。
    /// 失敗の後は、次に書けたbufferにanchorを付ける
    @discardableResult
    public func write(samples: [Float], bufferStartMS: Int64) throws -> Int64 {
        let first = writtenSamples
        guard !samples.isEmpty else { return first }
        let anchor = anchorClock.anchor(forBufferStartingAt: first, wallClockMS: bufferStartMS)
        do {
            try pcm.write(contentsOf: CapturePCM.encode(samples))
        } catch {
            try? pcm.truncate(atOffset: UInt64(first) * UInt64(CapturePCM.bytesPerSample))
            anchorClock.reset()
            throw error
        }
        writtenSamples += Int64(samples.count)
        // sampleは書けたがmetaを書けなかった時、anchorを出した記憶を残すと、以後anchorが付かず時刻が求まらなくなる。
        // 書けなかった行は、次のbufferで付け直す
        let device = pendingDevice
        pendingDevice = nil
        do {
            if let anchor { try append(.anchor(anchor)) }
            if let device { try append(.device(sample: first, device: device)) }
        } catch {
            anchorClock.reset()
            if pendingDevice == nil { pendingDevice = device }
            throw error
        }
        return first
    }

    /// `sample`から`endSample`の手前までの方位を書く
    public func appendDirection(sample: Int64, endSample: Int64, direction: Direction) throws {
        try append(.direction(sample: sample, endSample: endSample, direction: direction))
    }

    /// 取り込みの状態の記録（表示と調査用）
    public func appendState(_ state: CaptureSourceState, reason: String?, ms: Int64) throws {
        try append(.state(sample: writtenSamples, ms: ms, state: state, reason: reason))
    }

    /// 書き込み済みの位置（pcmのsample数とmetaのbyte数）。小片のようなまとまりを書く前に控え、
    /// 途中で失敗した時・書き手が落ちた後に、まとまりの先頭へ`rollback`で戻すのに使う
    public func checkpoint() throws -> RawAudioCheckpoint {
        RawAudioCheckpoint(samples: writtenSamples, metaBytes: try meta.offset())
    }

    /// `checkpoint`より後に書いたsampleとmetaの行を捨てる。既に`checkpoint`以前しか無ければ何もしない。
    /// 次に書くbufferには、必ずanchorを付け直す。戻した後のmetaに入力機器の行が無ければ、機器の行も付け直す
    /// （戻した先より前にdevice行が無いと、以後の音声の入力機器が分からなくなるため）
    public func rollback(to checkpoint: RawAudioCheckpoint) throws {
        let pcmBytes = UInt64(checkpoint.samples) * UInt64(CapturePCM.bytesPerSample)
        if try pcm.seekToEnd() > pcmBytes {
            try pcm.truncate(atOffset: pcmBytes)
            try pcm.seekToEnd()
        }
        writtenSamples = min(writtenSamples, checkpoint.samples)
        if try meta.seekToEnd() > checkpoint.metaBytes {
            try meta.truncate(atOffset: checkpoint.metaBytes)
            try meta.seekToEnd()
        }
        anchorClock.reset()
        // 捨てた行を、時刻対応から外す
        let url = CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source)
        timeline = CaptureTimeline(lines: try MetaTailReader(url: url).readNew())
        pendingDevice = timeline.devices.isEmpty ? lastNotedDevice : nil
    }

    public func close() {
        try? pcm.close()
        try? meta.close()
    }

    private func append(_ line: CaptureMetaLine) throws {
        try meta.write(contentsOf: Data((try line.encodedLine() + "\n").utf8))
        timeline.apply(line)
    }
}

/// `RawAudioWriter`の書き込み済みの位置。書き手が落ちても戻れるよう、保存できる形にしてある
public struct RawAudioCheckpoint: Codable, Sendable, Equatable {
    public var samples: Int64
    public var metaBytes: UInt64

    public init(samples: Int64, metaBytes: UInt64) {
        self.samples = samples
        self.metaBytes = metaBytes
    }
}
