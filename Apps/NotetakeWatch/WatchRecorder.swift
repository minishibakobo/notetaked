import AVFoundation
import Foundation
import NotetakeCore
import SwiftUI
import WatchKit

/// Watchの録音状態と、AVAudioEngine → 20秒ごとのAAC小片 → `WCSession.transferFile`の一連を管理する。
/// 録音の継続は`.playAndRecord`と`UIBackgroundModes: [audio]`に頼る（G1で確かめた版）。
///
/// 並行性: 本体は`@MainActor`。実際のPCM書き込みとrotation判定は`ChunkWriter`（actor）に切り出し、
/// AVAudioEngineのtap callback（real-time thread）からは`AsyncStream`へ`yield`するだけにして、
/// 1本の`Task`が順番に`await writer.append(buffer)`する（buffer到着順を保つため。tap callbackから
/// bufferごとに個別の`Task`を積むとスケジューリング順序がFIFOである保証がない）。
/// 転送は`WatchChunkTransferQueue`、iPhoneを起こす合図は`WatchWakeSender`、音声の通知の購読は
/// `WatchAudioNotificationObserver`が受け持ち、ここは録音の開始・停止とそれらを呼ぶ順序だけを決める。
@MainActor
@Observable
final class WatchRecorder {
    /// tap callback（audioスレッド）からfeedTaskへbufferを渡すための値型wrapper。
    /// `@unchecked Sendable`の根拠: tapはyield後にbufferへ触れず、受け取ったfeedTaskだけが読む（`Recorder.CapturedBuffer`と同じ）
    private struct CapturedBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        /// tapの`when.hostTime`。feedTaskが壁時計へ写して小片の開始時刻にする
        let hostTime: UInt64
    }

    private enum DefaultsKey {
        static let ownerName = "ownerName"
        static let recordingIntent = "recordingIntent"
    }

    private static let chunkDurationSeconds: Double = 20
    /// `tapQueue`の記録と電池残量の読み直しの間隔
    private static let sampleIntervalMS: Int64 = 1000

    /// 録音の状態。`dispatch(_:)`だけが書き換える（reducerを通さず直接触らない）
    private(set) var phase: WatchRecordingPhase = .idle
    /// 画面の再評価用の現在時刻（ms）。経過時間のtimerが毎秒更新する。
    /// reducerにtickは無いので、前面のままbufferが途絶えた時に`display`が「音声が届いていません」へ
    /// 変わるのは、この更新で`display`が再評価されるため（bufferのたびには更新しない）
    private(set) var nowMS: Int64 = Date().epochMS
    /// 転送が終わっていない小片のfile名。転送の完了は`WatchChunkTransferQueue`が数える
    var pendingNames: Set<String> {
        transferQueue.pendingNames
    }
    /// 前回の録音が終わらないまま閉じられた（録音したい状態が残っている）。開始すると消える
    private(set) var interruptedOnLaunch = false
    var lastError: String?

    var pendingTransfers: Int {
        pendingNames.count
    }

    var display: WatchRecordingDisplay {
        WatchRecordingReducer.display(phase, nowMS: nowMS, queueDepth: max(0, queueCounter.value))
    }

    /// 停止ボタンを出すか。音声が途絶えて警告中でも`true`（止まった扱いにするのは`.halted`だけ）
    var isRecording: Bool {
        display.isActive
    }

    /// 収録に載せる自分の名前。今はUserDefaultsのみ（`WCSession.applicationContext`経由でiPhoneから
    /// 受け取るのは将来の拡張）。
    var ownerName: String {
        didSet { UserDefaults.standard.set(ownerName, forKey: DefaultsKey.ownerName) }
    }

    /// `mediaServicesWereReset`の後は作り直す（同じengineを使い回さない）
    @ObservationIgnored private var engine = AVAudioEngine()
    private var bufferContinuation: AsyncStream<CapturedBuffer>.Continuation?
    private var feedTask: Task<Void, Never>?
    private var elapsedTask: Task<Void, Never>?
    private var writer: ChunkWriter?
    private var queueCounter = QueueDepthCounter()
    private let obsLog: WatchObsLog
    private let notifier: DeadManNotifier
    private let transferQueue: WatchChunkTransferQueue
    private let wakeSender: WatchWakeSender
    @ObservationIgnored private let audioNotifications = WatchAudioNotificationObserver()
    /// 最後に閉じた小片。到達できるようになった時の合図に使う
    @ObservationIgnored private var lastClosedChunk: (device: String, session: String, index: Int)?
    /// 後始末で積み残しのbufferを書いている間のsession。`recoverChunks`が録音中として扱う
    @ObservationIgnored private var drainingSessionID: String?
    /// 録音したい状態。開始で立て、停止・自動停止で下ろす
    @ObservationIgnored private var intent = WatchRecordingIntent(wantsRecording: false, session: nil, startedAtMS: nil)
    /// 録音中のsession ID。記録の`session`に載せる
    private var currentSessionID: String?
    /// 実行中の`tearDown`の後始末。終わるまで`start()`を始めない（前のsessionの`setActive(false)`が
    /// 新しいsessionを巻き込まないように）
    private var tearDownTask: Task<Void, Never>?
    /// timerが毎秒読み直す電池残量（0...1）。負の値（監視が無効など）はnil
    @ObservationIgnored private var cachedBatteryLevel: Double?

    init() {
        let obsLog = WatchObsLog(directory: Self.obsDirectory(), device: WatchIdentity.deviceID())
        self.obsLog = obsLog
        notifier = DeadManNotifier()
        transferQueue = WatchChunkTransferQueue(chunksDirectory: Self.chunksDirectory(), obsLog: obsLog)
        wakeSender = WatchWakeSender(obsLog: obsLog)
        ownerName = UserDefaults.standard.string(forKey: DefaultsKey.ownerName) ?? "私"
        intent = Self.loadIntent()
        interruptedOnLaunch = intent.interruptedOnLaunch(isRecording: false)
        transferQueue.activeSession = { [weak self] in
            guard let self else { return nil }
            return WatchChunkStorePolicy.activeSession(current: self.currentSessionID, draining: self.drainingSessionID)
        }
        transferQueue.onError = { [weak self] message in self?.lastError = message }
        transferQueue.onReachable = { [weak self] in self?.reachabilityChanged() }
        // 前回の異常終了などで送り切れなかった小片は、活性化の後の`recoverChunks()`が
        // diskの小片から決めて再送・確認・破棄する（`WatchChunkTransferQueue`のactivationDidCompleteWith）
        let launchedAtMS = Date().epochMS
        obsLog.resendLeftovers(nowMS: launchedAtMS)
        obsLog.record(.init(atMS: launchedAtMS, event: .launched))
        audioNotifications.start(
            handlers: .init(
                interruptionBegan: { [weak self] detail in self?.interruptionBegan(detail: detail) },
                interruptionEnded: { [weak self] shouldResume in self?.interruptionEnded(shouldResume: shouldResume) },
                mediaServicesReset: { [weak self] in self?.mediaServicesReset() },
                configurationChanged: { [weak self] in self?.configurationChanged() }),
            engine: engine)
    }

    // MARK: - Recording

    func start() {
        guard !isRecording else { return }
        if let pending = tearDownTask {
            Task { @MainActor [weak self] in
                await pending.value
                self?.start()
            }
            return
        }
        lastError = nil
        interruptedOnLaunch = false
        notifier.requestAuthorizationIfNeeded()

        let audioSession = AVAudioSession.sharedInstance()
        do {
            // 手首を下げても録れ続けるか（G1）を確かめた版。通知音を消さないため`.record`でなく`.playAndRecord`
            try audioSession.setCategory(.playAndRecord, mode: .default)
            try audioSession.setActive(true)
        } catch {
            startFailed("マイクの初期化に失敗しました: \(error.localizedDescription)", session: nil)
            return
        }

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        let sessionStartMS = Date().epochMS
        let sessionID: String = String(sessionStartMS)

        let writer: ChunkWriter
        do {
            writer = try ChunkWriter(
                session: sessionID,
                inputFormat: inputFormat,
                device: WatchIdentity.deviceID(),
                deviceName: WatchIdentity.deviceName,
                owner: ownerName,
                chunkDurationSeconds: Self.chunkDurationSeconds,
                chunksDirectory: Self.chunksDirectory()
            )
        } catch {
            try? audioSession.setActive(false)
            startFailed("録音ファイルの作成に失敗しました: \(error.localizedDescription)", session: sessionID)
            return
        }
        self.writer = writer

        let (stream, continuation) = AsyncStream<CapturedBuffer>.makeStream()
        bufferContinuation = continuation
        let counter = QueueDepthCounter()
        queueCounter = counter
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        cachedBatteryLevel = Self.currentBatteryLevel()
        // このclosureはreal-time audio threadから呼ばれる。`AVAudioNodeTapBlock`はSDK上`@Sendable`で
        // ないため、`@MainActor`なこのクラスの中で書いたclosureはそのままだとMainActor隔離と推論され、
        // 実行時にexecutor検査で落ちる（2026-09-13の実機クラッシュ）。`@Sendable`を明示して隔離を外す。
        // `continuation`と`counter`はSendableで、`self`やactorには触れない。
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { @Sendable buffer, when in
            // yieldの前に増やす（feedTaskの`decrement()`が先に走って一瞬負になるのを防ぐ）
            counter.increment()
            continuation.yield(CapturedBuffer(buffer: buffer, hostTime: when.hostTime))
        }

        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            continuation.finish()
            bufferContinuation = nil
            self.writer = nil
            Task { _ = await writer.finish(isFinal: false) }
            try? audioSession.setActive(false)
            startFailed("録音の開始に失敗しました: \(error.localizedDescription)", session: sessionID)
            return
        }

        currentSessionID = sessionID
        let sampleRate: Double = inputFormat.sampleRate
        feedTask = Task { @MainActor [weak self] in
            var lastSampledAtMS: Int64 = 0
            var overflowGate = WatchOverflowGate()
            for await captured in stream {
                counter.decrement()
                let depth: Int = max(0, counter.value)
                let bufferMS: Int64 = Int64((Double(captured.buffer.frameLength) / sampleRate * 1000).rounded())
                let arrivedAtMS: Int64 = Date().epochMS
                guard let self else { return }
                // 毎bufferでは`@Observable`の状態を変えない。1秒に1回だけreducerへ渡し、
                // 深さの記録もその時だけ行う（feedTaskが詰まっている間は記録が飛ぶ）
                // 止まった後に始め直した別sessionの状態を、古いfeedTaskの残りbufferで動かさない
                if arrivedAtMS - lastSampledAtMS >= Self.sampleIntervalMS, self.currentSessionID == sessionID {
                    lastSampledAtMS = arrivedAtMS
                    self.dispatch(.bufferArrived(atMS: arrivedAtMS))
                    self.obsLog.record(
                        .init(
                            atMS: arrivedAtMS, event: .tapQueue, session: sessionID,
                            detail: "est:depth*bufferMS", value: Double(depth), lagMS: Int64(depth) * bufferMS))
                }
                switch overflowGate.decide(depth: depth) {
                case .write:
                    break
                case .drop:
                    continue
                case .dropStartingOverflow:
                    // 待ち行列が上限を超えた。このbufferを捨てて今の小片を閉じ、下限まで捨て続ける
                    self.handle(await writer.closeForOverflow(), session: sessionID)
                    continue
                case .resume(let droppedBuffers, let maxDepth):
                    self.obsLog.record(
                        .init(
                            atMS: arrivedAtMS, event: .queueOverflow, session: sessionID,
                            detail: "dropped_buffers=\(droppedBuffers)", value: Double(maxDepth)))
                }
                let wallMS: Int64 = Self.wallMS(forHostTime: captured.hostTime)
                let context = ChunkAppendContext(batteryLevel: self.cachedBatteryLevel, queueDepth: depth)
                self.handle(await writer.append(captured.buffer, wallMS: wallMS, context: context), session: sessionID)
            }
        }

        nowMS = sessionStartMS
        dispatch(.started(atMS: sessionStartMS))
        saveIntent(WatchRecordingIntent(wantsRecording: true, session: sessionID, startedAtMS: sessionStartMS))
        obsLog.record(.init(atMS: sessionStartMS, event: .started, session: sessionID, detail: "category=playAndRecord"))
        startElapsedTimer()
    }

    func stop() {
        guard isRecording else { return }
        let stoppedAtMS = Date().epochMS
        dispatch(.stopped(atMS: stoppedAtMS))
        saveIntent(WatchRecordingIntent(wantsRecording: false, session: nil, startedAtMS: nil))
        obsLog.record(.init(atMS: stoppedAtMS, event: .stopped, session: currentSessionID))
        tearDown(isFinal: true)
    }

    /// 録音の後始末。`stop()`と、録音中に`.halted`へ移った時（`dispatch`）の両方から呼ぶ。
    /// 音声の入口を止め、積み残しのbufferを書き切って最後の小片を閉じ、記録をiPhoneへ送る。
    /// `isFinal`は利用者の停止と自動停止の時だけ`true`（haltedで閉じた小片には付けない）
    private func tearDown(isFinal: Bool) {
        elapsedTask?.cancel()
        elapsedTask = nil

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        bufferContinuation?.finish()
        bufferContinuation = nil

        let writer = self.writer
        self.writer = nil
        let feedTask = self.feedTask
        self.feedTask = nil
        let endingSessionID = currentSessionID
        drainingSessionID = currentSessionID
        currentSessionID = nil

        // feedTaskが積み残しのbufferを全部writerへ渡し終えるのを待ってから、最後の小片を
        // 閉じて転送する（そうしないと末尾の数百msが失われる）。
        tearDownTask = Task { @MainActor [weak self] in
            await feedTask?.value
            if let metadata = await writer?.finish(isFinal: isFinal) {
                self?.chunkClosed(metadata)
            }
            // 利用者の停止と自動停止だけが収録の終わり。止まり（halted）は小片の続きが来るかもしれないので印を送らない
            if isFinal, let endingSessionID {
                self?.sendEndMark(session: endingSessionID)
            }
            self?.drainingSessionID = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            self?.obsLog.ship(nowMS: Date().epochMS)
            // 止まった記録をshipした後に、最後の合図を1回送る。最後の小片が空で小片ごとの合図が
            // 0回でも、小片ごとの合図が間隔で捨てられていても、iPhoneを起こして止まりを処理させる
            self?.wakeSender.sendFinal(lastClosed: self?.lastClosedChunk)
            self?.transferQueue.recoverChunks()
            self?.tearDownTask = nil
        }
    }

    /// 唯一の`phase`の更新口。録音中から`.halted`へ移った時は、止まった理由を記録して後始末する。
    /// `phase`は`.halted`のまま残し、画面に「止まりました」を出し続ける。中断が終わっても自動では再開しない
    private func dispatch(_ event: WatchRecordingEvent) {
        let previous = phase
        let next = WatchRecordingReducer.reduce(previous, event, queueDepth: max(0, queueCounter.value))
        phase = next
        notifier.apply(
            WatchDeadMan.action(for: event, chunkClosedAtMS: nil, previous: previous, next: next),
            nowMS: Date().epochMS)
        guard case .recording = previous, case .halted(let reason, let atMS, let detail) = next else { return }
        if reason == .autoStopped {
            // 自動停止は`auto_stopped`の1行だけを書く（同じ時刻の`halted`は書かない）
            obsLog.record(
                .init(atMS: atMS, event: .autoStopped, session: currentSessionID, haltReason: .autoStopped))
            saveIntent(WatchRecordingIntent(wantsRecording: false, session: nil, startedAtMS: nil))
        } else {
            obsLog.record(
                .init(
                    atMS: atMS, event: .halted, session: currentSessionID, detail: Self.haltDetail(reason, detail),
                    haltReason: reason))
        }
        notifier.notifyHalted(reason: reason)
        if WKApplication.shared().applicationState == .active {
            WKInterfaceDevice.current().play(.failure)
        }
        tearDown(isFinal: reason == .autoStopped)
    }

    private static func haltDetail(_ reason: WatchHaltReason, _ detail: String?) -> String {
        guard let detail else { return reason.rawValue }
        return "\(reason.rawValue): \(detail)"
    }

    private func startFailed(_ message: String, session: String?) {
        lastError = message
        let failedAtMS = Date().epochMS
        dispatch(.startFailed(atMS: failedAtMS, message: message))
        obsLog.record(.init(atMS: failedAtMS, event: .startFailed, session: session, detail: message))
    }

    /// 前面のscenePhaseを記録し、前面へ戻った時はbufferが途絶えていないかをreducerに判定させる
    func scenePhaseChanged(_ scenePhase: ScenePhase) {
        let changedAtMS = Date().epochMS
        let name: String
        switch scenePhase {
        case .active: name = "active"
        case .inactive: name = "inactive"
        case .background: name = "background"
        @unknown default: name = "unknown"
        }
        obsLog.record(.init(atMS: changedAtMS, event: .scenePhase, session: currentSessionID, detail: name))
        if scenePhase == .active {
            nowMS = changedAtMS
            dispatch(.becameActive(atMS: changedAtMS))
        }
    }

    /// `ChunkWriter`の結果を受ける。小片が閉じていれば転送と記録、書き込みの失敗なら停止へ
    private func handle(_ outcome: ChunkWriter.AppendOutcome, session: String) {
        switch outcome {
        case .ok:
            break
        case .chunkQueued(let metadata):
            chunkClosed(metadata)
        case .chunkQueuedThenWriteFailed(let metadata, let message):
            chunkClosed(metadata)
            writeFailed(message, session: session)
        case .writeFailed(let message):
            writeFailed(message, session: session)
        }
    }

    // MARK: - Recording intent

    private func saveIntent(_ newIntent: WatchRecordingIntent) {
        intent = newIntent
        if let data = try? JSONEncoder().encode(newIntent) {
            UserDefaults.standard.set(data, forKey: DefaultsKey.recordingIntent)
        }
    }

    private static func loadIntent() -> WatchRecordingIntent {
        guard
            let data = UserDefaults.standard.data(forKey: DefaultsKey.recordingIntent),
            let stored = try? JSONDecoder().decode(WatchRecordingIntent.self, from: data)
        else {
            return WatchRecordingIntent(wantsRecording: false, session: nil, startedAtMS: nil)
        }
        return stored
    }

    /// 経過時間のtimerと、小片を閉じた時の両方で見る（背面でtimerが遅れても小片の区切りで止まる）
    private func autoStopIfDue(nowMS: Int64) {
        guard case .recording = phase, intent.shouldAutoStop(nowMS: nowMS) else { return }
        dispatch(.autoStopped(atMS: nowMS))
    }

    // MARK: - Audio notifications

    private func interruptionBegan(detail: String) {
        let atMS = Date().epochMS
        obsLog.record(.init(atMS: atMS, event: .interruptionBegan, session: currentSessionID, detail: detail))
        dispatch(.interruptionBegan(atMS: atMS))
    }

    private func interruptionEnded(shouldResume: Bool) {
        let atMS = Date().epochMS
        obsLog.record(
            .init(
                atMS: atMS, event: .interruptionEnded, session: currentSessionID,
                detail: "shouldResume:\(shouldResume)"))
        // 自動では再開しない（reducerも`.halted`から戻さない）
        dispatch(.interruptionEnded(atMS: atMS, shouldResume: shouldResume))
    }

    private func mediaServicesReset() {
        let atMS = Date().epochMS
        obsLog.record(.init(atMS: atMS, event: .mediaServicesReset, session: currentSessionID))
        dispatch(.mediaServicesReset(atMS: atMS))
        // 録音中なら上の`dispatch`の後始末が古いengineを止めている。同じengineは使い回さず、新しく作る
        engine = AVAudioEngine()
        audioNotifications.observeConfigurationChange(of: engine)
    }

    private func configurationChanged() {
        let atMS = Date().epochMS
        // 通知はTask経由で遅れて届く。停止直後の始め直しで、前の`setActive`由来の通知が新しいsessionへ
        // 届いても、engineが動いていれば健全な録音なので記録だけして止めない
        if engine.isRunning {
            obsLog.record(
                .init(
                    atMS: atMS, event: .configurationChanged, session: currentSessionID,
                    detail: "ignored: engine_running"))
            return
        }
        obsLog.record(.init(atMS: atMS, event: .configurationChanged, session: currentSessionID))
        dispatch(.configurationChanged(atMS: atMS))
    }

    // MARK: - Timer

    private func startElapsedTimer() {
        elapsedTask = Task { @MainActor [weak self] in
            while let self, self.isRecording {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, self.isRecording else { return }
                // `nowMS`の更新で`display`が再評価される。bufferが途絶えて`dispatch`が呼ばれない間も
                // 「録音中」のまま固まらず、noAudioHaltMSを超えたら警告に変わる
                let now = Date().epochMS
                self.nowMS = now
                self.cachedBatteryLevel = Self.currentBatteryLevel()
                self.autoStopIfDue(nowMS: now)
            }
        }
    }

    // MARK: - Chunks

    /// 小片が閉じた時の後始末。転送に載せ、記録に残し、iPhoneを起こす合図を送り、止まった通知の予約を延ばす。
    /// 合図は`transferFile`の後に送る（起きたiPhoneに小片が先に積まれているように）
    private func chunkClosed(_ metadata: WatchChunkMetadata) {
        let closedAtMS: Int64 = Date().epochMS
        let fileURL = ChunkFiles.audioURL(
            directory: Self.chunksDirectory(), session: metadata.session, index: metadata.index)
        transferQueue.queueTransfer(fileURL: fileURL, metadata: metadata)
        lastClosedChunk = (metadata.device, metadata.session, metadata.index)
        let reachable = wakeSender.isReachableNow
        obsLog.record(
            .init(
                atMS: closedAtMS, event: .chunkClosed, session: metadata.session, index: metadata.index,
                value: metadata.maxDBFS, batteryLevel: metadata.batteryLevel ?? cachedBatteryLevel,
                isReachable: reachable))
        wakeSender.send(
            device: metadata.device, session: metadata.session, index: metadata.index, isReachable: reachable)
        notifier.apply(
            WatchDeadMan.action(for: nil, chunkClosedAtMS: closedAtMS, previous: phase, next: phase),
            nowMS: closedAtMS)
        if (metadata.index + 1) % WatchObsLog.shipEveryChunks == 0 {
            obsLog.ship(nowMS: closedAtMS)
        }
        autoStopIfDue(nowMS: closedAtMS)
    }

    private func writeFailed(_ message: String, session: String) {
        // 同じsessionの初回だけ扱う。止まった後（tearDownでnilになる）に積み残しのbufferが
        // 失敗しても、重複して記録せず、始め直した別sessionも止めない
        guard currentSessionID == session else { return }
        lastError = message
        let failedAtMS = Date().epochMS
        obsLog.record(.init(atMS: failedAtMS, event: .writeFailed, session: session, detail: message))
        // 録音中でなければreducerが無視する（停止の後始末中に届いた失敗で止まった表示にしない）
        dispatch(.writeFailed(atMS: failedAtMS, message: message))
    }

    // MARK: - Transfer

    /// 停止の後に、収録の終わりの印を送る。最後に閉じた小片の番号を載せる。小片が1つも閉じていなければ送らない
    private func sendEndMark(session: String) {
        guard let last = lastClosedChunk, last.session == session else { return }
        transferQueue.sendEndMark(WatchRecordingEnd(session: session, lastIndex: last.index, device: last.device))
    }

    /// 到達できるようになった時。溜まった小片を先に処理させ、録音中か転送待ちがあれば合図を送る
    private func reachabilityChanged() {
        guard wakeSender.isReachableNow else { return }
        transferQueue.recoverChunks()
        guard isRecording || transferQueue.hasOutstandingTransfers, let last = lastClosedChunk else { return }
        wakeSender.send(device: last.device, session: last.session, index: last.index, isReachable: true)
    }

    // MARK: - Helpers

    /// 電池残量（0...1）。監視が無効などで負の値が返る時はnil
    private static func currentBatteryLevel() -> Double? {
        let level = Double(WKInterfaceDevice.current().batteryLevel)
        return level < 0 ? nil : level
    }

    /// bufferのhostTimeを壁時計（epoch ms）へ写す
    private static func wallMS(forHostTime hostTime: UInt64) -> Int64 {
        WatchChunkClock.wallMS(
            hostTime: hostTime, nowHostTime: mach_absolute_time(), nowWallMS: Date().epochMS,
            ticksToNanos: { UInt64(AVAudioTime.seconds(forHostTime: $0) * 1_000_000_000) })
    }

    private static func chunksDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("chunks", isDirectory: true)
    }

    private static func obsDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("obs", isDirectory: true)
    }
}
