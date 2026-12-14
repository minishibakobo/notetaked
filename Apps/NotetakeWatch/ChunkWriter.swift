import AVFoundation
import Foundation
import NotetakeCore
import Synchronization

/// 現在の小片ファイルへPCM bufferを直列に書き込み、累積frame数が`chunkDurationSeconds`分に達したら
/// 閉じて次のファイルへrotateする。小片は開いた時点でsidecar（未完了）を書き、閉じた時に完了へ書き直す。
/// 閉じた小片の転送は呼び出し側（`WatchRecorder.chunkClosed`）が行う。
/// `AVAudioFile`はcompressed(AAC)設定で開き、`commonFormat`/`interleaved`はtapのnative formatに
/// 合わせるため変換無しで書き込める（sample rateもtapのnative rateをそのまま使い、Watch側では
/// 16kHzへのresampleをしない。実際のsample rateは`WatchChunkMetadata.sampleRate`でiPhone側へ伝える）。
actor ChunkWriter {
    enum AppendOutcome: Sendable, Equatable {
        case ok
        case chunkQueued(WatchChunkMetadata)
        /// 小片は閉じたが、次の小片を開けなかった
        case chunkQueuedThenWriteFailed(WatchChunkMetadata, String)
        case writeFailed(String)
    }

    private let session: String
    private let sampleRate: Double
    private let device: String
    private let deviceName: String
    private let owner: String
    private let chunkFrameLimit: AVAudioFramePosition
    private let chunksDirectory: URL
    private let fileSettings: [String: Any]
    private let commonFormat: AVAudioCommonFormat
    private let interleaved: Bool

    private var index = 0
    private var currentFile: AVAudioFile?
    private var currentURL: URL?
    private var currentOpenedAtMS: Int64
    private var framesWrittenInChunk: AVAudioFramePosition = 0
    /// 待ち行列の溢れで閉じたい。次のbufferを書く直前に閉じる（停止の時に空の小片を作らない）
    private var closeBeforeNextWrite = false
    private var clock: WatchChunkClock
    private var telemetry = ChunkTelemetry()

    init(
        session: String,
        inputFormat: AVAudioFormat,
        device: String,
        deviceName: String,
        owner: String,
        chunkDurationSeconds: Double,
        chunksDirectory: URL
    ) throws {
        self.session = session
        self.sampleRate = inputFormat.sampleRate
        self.device = device
        self.deviceName = deviceName
        self.owner = owner
        self.chunkFrameLimit = AVAudioFramePosition(
            (chunkDurationSeconds * inputFormat.sampleRate).rounded())
        self.chunksDirectory = chunksDirectory
        self.commonFormat = inputFormat.commonFormat
        self.interleaved = inputFormat.isInterleaved
        self.clock = WatchChunkClock(sampleRate: inputFormat.sampleRate)
        self.fileSettings = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: inputFormat.sampleRate,
            AVNumberOfChannelsKey: Int(inputFormat.channelCount),
            AVEncoderBitRateKey: 32000,
        ]
        try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
        let openedAtMS = Date().epochMS
        let (file, url) = try Self.openFile(
            directory: chunksDirectory, session: session, index: 0, settings: fileSettings,
            commonFormat: commonFormat, interleaved: interleaved)
        self.currentFile = file
        self.currentURL = url
        self.currentOpenedAtMS = openedAtMS
        Self.writeSidecar(
            for: url, complete: false,
            metadata: Self.makeMetadata(
                session: session, index: 0, startAtMS: openedAtMS, sampleRate: inputFormat.sampleRate,
                device: device, deviceName: deviceName, owner: owner),
            openedAtMS: openedAtMS, durationMS: nil)
    }

    /// bufferを現在のfileへ書き込む。`wallMS`はそのbufferの壁時計での時刻。小片の最初のbufferなら、
    /// それを小片の開始にする。rotationの閾値に達したら閉じて次のfileを開く。
    func append(_ buffer: sending AVAudioPCMBuffer, wallMS: Int64, context: ChunkAppendContext) -> AppendOutcome {
        // 上限に達していても、次のbufferが来るまで閉じない。停止で閉じる小片が空にならず`isFinal`を付けられる
        var rotated: WatchChunkMetadata?
        if WatchChunkRotation.shouldCloseBeforeWriting(
            framesInChunk: Int64(framesWrittenInChunk), limit: Int64(chunkFrameLimit), overflowPending: closeBeforeNextWrite)
        {
            closeBeforeNextWrite = false
            let outcome = rotate()
            switch outcome {
            case .chunkQueued(let metadata):
                rotated = metadata
            case .ok:
                break
            case .chunkQueuedThenWriteFailed, .writeFailed:
                return outcome
            }
        }
        guard let currentFile, let currentURL else {
            if let rotated { return .chunkQueuedThenWriteFailed(rotated, "録音ファイルが開かれていません") }
            return .writeFailed("録音ファイルが開かれていません")
        }
        do {
            try currentFile.write(from: buffer)
        } catch {
            let message = "小片の書き込みに失敗しました: \(error.localizedDescription)"
            if let rotated { return .chunkQueuedThenWriteFailed(rotated, message) }
            return .writeFailed(message)
        }
        let frames = AVAudioFramePosition(buffer.frameLength)
        framesWrittenInChunk += frames
        if clock.bufferArrived(wallMS: wallMS, frames: Int(frames)) {
            // 開いた時の仮の`startAtMS`を、最初のbufferの時刻で1回だけ書き直す
            Self.writeSidecar(
                for: currentURL, complete: false, metadata: baseMetadata(startAtMS: wallMS),
                openedAtMS: currentOpenedAtMS, durationMS: nil)
        }
        telemetry.add(
            dbfs: AudioLevel.dbfs(buffer), batteryLevel: context.batteryLevel, queueDepth: context.queueDepth)
        if let rotated { return .chunkQueued(rotated) }
        return .ok
    }

    /// 待ち行列の溢れで今の小片を閉じる印を付ける（最後の小片ではないので`isFinal`は付けない）。
    /// 実際に閉じるのは次のbufferを書く直前で、次の小片はそのbufferで始まる
    func closeForOverflow() -> AppendOutcome {
        closeBeforeNextWrite = true
        return .ok
    }

    /// 収録停止時。書きかけの最後の小片があれば閉じる。戻り値は閉じた小片のmetadata。
    /// `isFinal`は利用者の停止と自動停止の時だけ`true`
    func finish(isFinal: Bool) -> WatchChunkMetadata? {
        sealCurrentFile(isFinal: isFinal)
    }

    private func rotate() -> AppendOutcome {
        let queued = sealCurrentFile(isFinal: false)
        // 何も書けていない小片は消えて番号を使わない（indexに穴を作らない）
        if queued != nil { index += 1 }
        do {
            try openNextFile()
        } catch {
            let message = "次の小片ファイルの作成に失敗しました: \(error.localizedDescription)"
            if let queued {
                return .chunkQueuedThenWriteFailed(queued, message)
            }
            return .writeFailed(message)
        }
        if let queued {
            return .chunkQueued(queued)
        }
        return .ok
    }

    /// 非asyncなactor initはnonisolatedで隔離メソッドを呼べないため、
    /// ファイルを開く処理はstaticにしてinitと`openNextFile()`の両方から使う
    private static func openFile(
        directory: URL, session: String, index: Int, settings: [String: Any],
        commonFormat: AVAudioCommonFormat, interleaved: Bool
    ) throws -> (AVAudioFile, URL) {
        let url = ChunkFiles.audioURL(directory: directory, session: session, index: index)
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: commonFormat, interleaved: interleaved)
        return (file, url)
    }

    private func openNextFile() throws {
        let (file, url) = try Self.openFile(
            directory: chunksDirectory, session: session, index: index, settings: fileSettings,
            commonFormat: commonFormat, interleaved: interleaved)
        currentFile = file
        currentURL = url
        currentOpenedAtMS = Date().epochMS
        Self.writeSidecar(
            for: url, complete: false, metadata: baseMetadata(startAtMS: currentOpenedAtMS),
            openedAtMS: currentOpenedAtMS, durationMS: nil)
    }

    /// 今の小片を閉じてsidecarを完了にする。何も書けていなければfileとsidecarを消して`nil`
    private func sealCurrentFile(isFinal: Bool) -> WatchChunkMetadata? {
        guard let url = currentURL else { return nil }
        currentFile = nil
        currentURL = nil
        framesWrittenInChunk = 0
        guard let closed = clock.closeChunk() else {
            // 何も書けていない（開始直後に停止した等）空fileは転送せず捨てる。
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: ChunkFiles.sidecarURL(for: url))
            telemetry.reset()
            return nil
        }
        var base = baseMetadata(startAtMS: closed.startMS)
        base.durationMS = closed.durationMS
        base.isFinal = isFinal ? true : nil
        let metadata: WatchChunkMetadata = telemetry.applied(to: base)
        telemetry.reset()
        Self.writeSidecar(
            for: url, complete: true, metadata: metadata, openedAtMS: currentOpenedAtMS,
            durationMS: closed.durationMS)
        return metadata
    }

    private func baseMetadata(startAtMS: Int64) -> WatchChunkMetadata {
        Self.makeMetadata(
            session: session, index: index, startAtMS: startAtMS, sampleRate: sampleRate,
            device: device, deviceName: deviceName, owner: owner)
    }

    private static func makeMetadata(
        session: String, index: Int, startAtMS: Int64, sampleRate: Double,
        device: String, deviceName: String, owner: String
    ) -> WatchChunkMetadata {
        WatchChunkMetadata(
            session: session, index: index, startAtMS: startAtMS,
            sampleRate: sampleRate, device: device, deviceName: deviceName, owner: owner)
    }

    /// sidecarを`.atomic`で書く。失敗しても録音は止めない（その小片は強制終了の時に救えないだけ）
    private static func writeSidecar(
        for url: URL, complete: Bool, metadata: WatchChunkMetadata, openedAtMS: Int64, durationMS: Int64?
    ) {
        guard let json = try? metadata.encodedJSON() else { return }
        let sidecar = WatchChunkSidecar(
            complete: complete, session: metadata.session, index: metadata.index, openedAtMS: openedAtMS,
            durationMS: durationMS, metadataJSON: json)
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? data.write(to: ChunkFiles.sidecarURL(for: url), options: .atomic)
    }
}
