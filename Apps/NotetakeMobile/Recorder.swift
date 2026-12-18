import AVFoundation
import Foundation
import NotetakeCore
import NotetakeEngine

enum RecorderError: Error {
    case alreadyRunning
    case notRunning
    case microphoneUnavailable
}

/// マイク入力（AVCaptureSession）→ 16kHz mono → `LiveRecordingSession`（生音声の保存と、速報Sの1系統の文字起こし）をつなぐiPhone側のマイク収録。
/// 空間収録（FOA）対応機材ではW chを`LiveRecordingSession`へ、4chをDirectionEstimatorへ流し、発話ごとの方位と、
/// 1秒ごとの方位（生音声のmetaの`direction`行）を作る
@available(iOS 26, *)
actor Recorder {
    private struct CapturedBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    /// AVCaptureAudioDataOutputのdelegate。CMSampleBufferをAVAudioPCMBufferへコピーしてactorへ渡す
    private final class SampleDelegate: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        let continuation: AsyncStream<CapturedBuffer>.Continuation
        let channelLayout: AVAudioChannelLayout?
        var bufferCount = 0

        init(continuation: AsyncStream<CapturedBuffer>.Continuation, channelLayout: AVAudioChannelLayout?) {
            self.continuation = continuation
            self.channelLayout = channelLayout
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
            else { return }
            let format: AVAudioFormat?
            if let channelLayout, asbd.pointee.mChannelsPerFrame == channelLayout.channelCount {
                format = AVAudioFormat(streamDescription: asbd, channelLayout: channelLayout)
            } else {
                format = AVAudioFormat(streamDescription: asbd)
            }
            let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
            if bufferCount == 0 { Diag.log("recorder: first buffer ch=\(asbd.pointee.mChannelsPerFrame) rate=\(asbd.pointee.mSampleRate) frames=\(frames) flags=\(asbd.pointee.mFormatFlags) bits=\(asbd.pointee.mBitsPerChannel)") }
            bufferCount += 1
            if format == nil { Diag.log("recorder: AVAudioFormat nil") }
            guard let format, frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
            pcm.frameLength = frames
            let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
            guard status == noErr else { Diag.log("recorder: copy status=\(status)"); return }
            continuation.yield(CapturedBuffer(buffer: pcm))
        }
    }

    private var session: AVCaptureSession?
    /// `start`が最初のawaitより前に立てる。actorは`await`の間に再入できるため、`session == nil`だけでは
    /// 準備中の2本目の`start`を弾けない（`defer`で成功・失敗のどの経路でも下ろす）
    private var isStarting = false
    private var delegate: SampleDelegate?
    private let queue = DispatchQueue(label: "io.github.bash0c7.notetake.capture")
    /// 収録中のライブ処理。区切りで新しいものへ替わる
    private var liveSession: LiveRecordingSession?
    /// 取り込みformat → 16kHz mono Float32（非FOA時）、または W ch のmono float → 16kHz mono Float32（FOA時）
    private var converter: AudioConverter?
    private var estimator = DirectionEstimator()
    private var input = InputDevice(name: "iPhone", uid: "", spatial: false)
    /// 方位の行を作る1秒の窓の先頭（生音声のsample番号と壁時計）。liveSessionが替わったら捨てる
    private var directionWindow: (sample: Int64, startMS: Int64)?
    private static let directionWindowSamples: Int64 = 16_000
    private var lastLevelDBFS: Double = -120
    private var ingestCount = 0
    /// 音量の通知先。収録中だけ持つ
    private var onLevel: (@Sendable (Int64, Double) -> Void)?
    /// 音量を最後に通知した時刻。通知を100ms以上あけるために持つ
    private var lastLevelNotifyAt: Date?
    private static let levelNotifyInterval: TimeInterval = 0.1
    private var axisE: Float = 0, axis1: Float = 0, axis2: Float = 0, axis3: Float = 0
    private func i1Str(_ v: Float) -> String { String(format: "%.3f", v) }

    private var bufferContinuation: AsyncStream<CapturedBuffer>.Continuation?
    private var feedTask: Task<Void, Never>?

    func currentInput() -> InputDevice { input }

    /// 発話ごとの方位を求める口。liveSessionが発話の壁時計の範囲を渡す。空間収録でなければnil
    private func direction(startMS: Int64, endMS: Int64) -> Direction? {
        input.spatial ? estimator.direction(from: startMS, to: endMS) : nil
    }

    private func directionProvider() -> @Sendable (Int64, Int64) async -> Direction? {
        { start, end in await self.direction(startMS: start, endMS: end) }
    }

    /// マイクを開いて収録を始める。`makeLiveSession`は、開いた入力機器と方位の口を受け取り、始め終えた
    /// `LiveRecordingSession`を返す（失敗したら投げる）。戻り値は始めたliveSession。
    /// `mixWithOthers`は、Watch受信モードの無音再生が動いている時に真にする。`AVCaptureSession`が組むaudio session
    /// （PlayAndRecord）を、無音再生を止めずに両立させる（理由は`WatchListener`）
    func start(
        mixWithOthers: Bool = false,
        makeLiveSession: @Sendable (InputDevice, @escaping @Sendable (Int64, Int64) async -> Direction?) async throws
            -> LiveRecordingSession,
        onLevel: @escaping @Sendable (Int64, Double) -> Void
    ) async throws -> LiveRecordingSession {
        guard session == nil, !isStarting else { throw RecorderError.alreadyRunning }
        isStarting = true
        defer { isStarting = false }
        guard let microphone = AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified) else {
            throw RecorderError.microphoneUnavailable
        }
        let deviceInput = try AVCaptureDeviceInput(device: microphone)
        let spatial = deviceInput.isMultichannelAudioModeSupported(.firstOrderAmbisonics)
        input = InputDevice(name: microphone.localizedName, uid: microphone.uniqueID, spatial: spatial)
        Diag.log("recorder: input=\(microphone.localizedName) spatial=\(spatial)")

        let liveSession = try await makeLiveSession(input, directionProvider())
        self.liveSession = liveSession
        self.converter = nil
        self.estimator = DirectionEstimator()
        self.directionWindow = nil
        self.lastLevelDBFS = -120
        self.onLevel = onLevel
        self.lastLevelNotifyAt = nil

        let (bufferStream, bufferContinuation) = AsyncStream<CapturedBuffer>.makeStream()
        self.bufferContinuation = bufferContinuation

        let foaLayout = spatial ? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_HOA_ACN_SN3D | 4) : nil
        let delegate = SampleDelegate(continuation: bufferContinuation, channelLayout: foaLayout)
        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(delegate, queue: queue)

        let session = AVCaptureSession()
        // `automaticallyConfiguresApplicationAudioSession`は既定の真のまま（マイクの選択・FOAの経路を変えない）。
        // 自動の設定はPlayAndRecordにするが、混ぜる指定は既定で無い（ヘッダの規定）ので、無音再生が
        // `.mixWithOthers`で動いている間だけ、同じ指定にそろえる（iOS 18以降のAPI。deployment targetはiOS 26）
        session.configuresApplicationAudioSessionToMixWithOthers = mixWithOthers
        session.beginConfiguration()
        guard session.canAddInput(deviceInput), session.canAddOutput(output) else {
            session.commitConfiguration()
            bufferContinuation.finish()
            self.bufferContinuation = nil
            self.liveSession = nil
            await liveSession.abort()
            throw RecorderError.microphoneUnavailable
        }
        session.addInput(deviceInput)
        session.addOutput(output)
        if spatial {
            deviceInput.multichannelAudioMode = .firstOrderAmbisonics
            output.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
        }
        session.commitConfiguration()
        session.startRunning()
        Diag.log("recorder: session running=\(session.isRunning) inputs=\(session.inputs.count) outputs=\(session.outputs.count)")

        self.session = session
        self.delegate = delegate

        feedTask = Task {
            for await captured in bufferStream {
                await self.ingest(captured.buffer)
            }
        }
        return liveSession
    }

    /// マイクを止めずに、収録を新しいliveSessionへ切り替える。新しいliveSessionを始めてから切り替えるので、
    /// 切り替えの間の音声は古い方へ入り、欠けない。古いliveSessionは閉じて（残りの合成は裏で待つ）返す
    func rotate(
        makeLiveSession: @Sendable (InputDevice, @escaping @Sendable (Int64, Int64) async -> Direction?) async throws
            -> LiveRecordingSession
    ) async throws -> (closed: LiveRecordingSession, started: LiveRecordingSession) {
        guard session != nil, let old = liveSession else { throw RecorderError.notRunning }
        let started = try await makeLiveSession(input, directionProvider())
        // `ingest`は`await`の間に再入されるので、切り替えは1つの同期の区間で行う
        liveSession = started
        directionWindow = nil
        await old.stop()
        return (old, started)
    }

    /// マイクを止め、収録を閉じる。閉じたliveSessionを返す（残りの合成の待ちは`settled()`）
    func stop() async -> LiveRecordingSession? {
        guard let session else { return nil }
        session.stopRunning()
        self.session = nil
        self.delegate = nil

        bufferContinuation?.finish()
        bufferContinuation = nil
        await feedTask?.value
        feedTask = nil

        let liveSession = self.liveSession
        self.liveSession = nil
        self.converter = nil
        self.onLevel = nil
        self.lastLevelNotifyAt = nil
        self.directionWindow = nil
        await liveSession?.stop()
        return liveSession
    }

    private func ingest(_ buffer: sending AVAudioPCMBuffer) async {
        guard let liveSession else { return }

        let monoSource: AVAudioPCMBuffer
        var foaChannels: (w: [Float], y: [Float], x: [Float])?
        if input.spatial, buffer.format.channelCount == 4 {
            guard let channels = Self.foaChannels(from: buffer) else {
                if ingestCount % 200 == 0 {
                    Diag.log("recorder: unsupported FOA format \(buffer.format)")
                }
                ingestCount += 1
                return
            }
            // 診断: 軸の対応を実機で割り出すため、各chとWの相関（音響インテンシティ成分）を50 bufferごとに出す
            if let data = buffer.floatChannelData, buffer.format.isInterleaved {
                let p = data[0]
                var e: Float = 0, i1: Float = 0, i2: Float = 0, i3: Float = 0
                for i in 0..<Int(buffer.frameLength) {
                    let w = p[i * 4]
                    e += w * w; i1 += w * p[i * 4 + 1]; i2 += w * p[i * 4 + 2]; i3 += w * p[i * 4 + 3]
                }
                axisE += e; axis1 += i1; axis2 += i2; axis3 += i3
                if ingestCount % 50 == 49 {
                    let n = max(axisE, 1e-9)
                    Diag.log("recorder: axes ch1=\(i1Str(axis1 / n)) ch2=\(i1Str(axis2 / n)) ch3=\(i1Str(axis3 / n)) E=\(i1Str(axisE))")
                    axisE = 0; axis1 = 0; axis2 = 0; axis3 = 0
                }
            }
            foaChannels = channels
            guard let mono = Self.monoBuffer(samples: channels.w, sampleRate: buffer.format.sampleRate) else { return }
            monoSource = mono
        } else {
            monoSource = buffer
        }

        if converter == nil {
            converter = try? AudioConverter(from: monoSource.format, to: PCMBuffer.captureFormat())
        }
        if converter == nil { Diag.log("recorder: converter nil from=\(monoSource.format)") }
        guard let converter, let converted = try? converter.convert(monoSource),
            let channel = converted.floatChannelData?[0]
        else { return }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))

        // 壁時計は、いま受け取った時刻から音声の長さだけ戻した先頭。生音声のanchorも方位も同じ基準で作る
        let now: Date = Date()
        let nowMS = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let durationMS = Int64((Double(buffer.frameLength) / buffer.format.sampleRate * 1000).rounded())
        let startMS = nowMS - durationMS
        if let foaChannels {
            estimator.add(w: foaChannels.w, y: foaChannels.y, x: foaChannels.x, startMS: startMS, endMS: nowMS)
        }
        lastLevelDBFS = AudioLevel.dbfs(converted)
        let elapsedEnough: Bool = lastLevelNotifyAt.map { now.timeIntervalSince($0) >= Self.levelNotifyInterval } ?? true
        if elapsedEnough, let onLevel {
            lastLevelNotifyAt = now
            onLevel(nowMS, lastLevelDBFS)
        }
        if ingestCount % 200 == 0 { Diag.log("recorder: fed frames=\(samples.count) dbfs=\(lastLevelDBFS)") }
        ingestCount += 1
        guard let first = await liveSession.feed(samples: samples, bufferStartMS: startMS) else { return }
        // feedの間に区切りで別のliveSessionへ替わっていたら、番号の違う窓へ足さない
        guard liveSession === self.liveSession, input.spatial else { return }
        await noteDirectionWindow(
            to: liveSession, firstSample: first, sampleCount: Int64(samples.count), startMS: startMS, endMS: nowMS)
    }

    /// 1秒ごとに、その窓の水平方位を生音声のmetaへ足す（収録後の確定が、発話の時間範囲の方位を作る材料）。
    /// 発話ごとの方位の問い合わせは古いフレームを捨てるので、窓の問い合わせは複製で行う
    private func noteDirectionWindow(
        to liveSession: LiveRecordingSession, firstSample: Int64, sampleCount: Int64, startMS: Int64, endMS: Int64
    ) async {
        let window = directionWindow ?? (sample: firstSample, startMS: startMS)
        directionWindow = window
        let end = firstSample + sampleCount
        guard end - window.sample >= Self.directionWindowSamples else { return }
        directionWindow = nil
        var probe = estimator
        guard let direction = probe.direction(from: window.startMS, to: endMS) else { return }
        await liveSession.noteDirection(sample: window.sample, endSample: end, direction: direction)
    }

    /// FOA 4ch buffer（ACN順: 0=W, 1=Y, 2=Z, 3=X）から、平置き（画面上向き）を前提に
    /// 水平面の2成分を取り出す。issue #2の実機データから、平置き時は+X（ambisonics数学上の
    /// 前後軸）が画面法線（鉛直方向）を指しており、水平面はY（左右軸）とZ（本来は上下軸）が
    /// 張っていると推定される（Apple公式文書には物理筐体との対応の記載が無く、この対応は
    /// 未確認の仮説。平置き以外の姿勢は非対応、DirectionEstimatorへの第3引数名は`x`のまま
    /// だが実体はZ chである点に注意）
    private static func foaChannels(from buffer: AVAudioPCMBuffer) -> (w: [Float], y: [Float], x: [Float])? {
        guard buffer.format.commonFormat == .pcmFormatFloat32, let data = buffer.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        if buffer.format.isInterleaved {
            let interleaved = data[0]
            var w = [Float](repeating: 0, count: count)
            var y = w
            var z = w
            for i in 0..<count {
                w[i] = interleaved[i * 4]
                y[i] = interleaved[i * 4 + 1]
                z[i] = interleaved[i * 4 + 2]
            }
            return (w, y, z)
        }
        return (
            Array(UnsafeBufferPointer(start: data[0], count: count)),
            Array(UnsafeBufferPointer(start: data[1], count: count)),
            Array(UnsafeBufferPointer(start: data[2], count: count)))
    }

    private static func monoBuffer(samples: [Float], sampleRate: Double) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let data = buffer.floatChannelData
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { data[0].update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}
