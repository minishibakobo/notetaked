import Foundation
import NotetakeCore
import NotetakeEngine

/// iPhone appの中心的な状態: 設定・Recorder・Watchの中継をまとめ、UIへ状態を出す
@MainActor
@Observable
final class MobileModel {
    // ContentViewが`$model.settings.ownerName`のようにBindingを辿れるよう`var`にする
    // （実際に再代入することはない）
    var settings = MobileSettings()

    private(set) var isRecording = false
    /// ライブ表示の状態。閉じた収録の遅れた再送は、表示中の収録のprefixと照らして混ぜない（Macと同じ`LiveDisplay`）
    private var display = LiveDisplay()
    /// 各発話の最初の暫定の判定。収録を開くたびに作り直す
    private var firstVolatile = FirstVolatileMarker()
    /// ライブ表示の発話。ライブの合成を止めているので、同じidの上書きは起きない
    var utterances: [Utterance] { display.utterances }
    /// L0（暫定）の文。確定すると消える
    var volatileText: String { display.volatile[.mic] ?? "" }
    /// `Documents`の収録（新しい順）
    private(set) var recordings: [RecordingEntry] = []
    /// ライブの層で処理中のWatchの収録の数。ContentViewに「Watch: N stream」で出す
    var watchStreams: Int { watchRelay.watchStreams }
    var lastError: String?
    /// 直近の取り込み音量。Recorderからの通知で伸び、取り込みの開始で作り直す
    private(set) var levelHistory = LevelHistory()
    /// 最後に確定した文字が出た時刻（epoch ms）。取り込みの開始で`nil`へ戻る
    private(set) var lastTextAtMS: Int64?
    /// iPhoneが組み立てたWatchの状態。小片の受領・記録・ライブの文字・受け取り箱の件数で更新する
    var watchStatus: WatchStatusSnapshot? { watchRelay.watchStatus }
    /// Watch受信モード（無音再生で背面に生き、Watchの小片を随時受け取る）
    var listeningMode: WatchListeningMode { listening.mode }

    private let recorder = Recorder()
    private let liveSessions = MobileLiveSessionFactory()
    /// 収録後の確定（L3の二段）
    let finalizer: MobileFinalizer
    /// 直前に使った収録のprefix。同じ秒に開始と区切りが重なってもprefixが衝突しないよう、開始時刻をずらすのに使う
    private var lastPrefix: String?
    /// 開いているマイクの収録。開く前に入れ、閉じる処理（`settled()`）を待ち終えた時に外す。
    /// `lastPrefix`は次の収録の準備中に先に替わるので、開いているかの判断には使わない
    private var openMicRecordings = OpenRecordingBook()
    private var recordingStartedAtMS: Int64?
    /// 開始と停止を1本の列にする。準備中の停止は開始が終わってから`recorder.stop()`へ届き、
    /// 再開は停止の完了を待つ（`Recorder.start`が`await`の間に再入されるのを避ける）
    private var lifecycleTask: Task<Void, Never>?

    /// Watchの小片をiPhoneの収録にする中継
    private let watchRelay: WatchRelayCoordinator
    private let listening = WatchListeningController()

    /// 収録が開いているかの問い合わせ。`finalizer`を`init`の中で先に作るため、問い合わせ先（`self`）は後から結ぶ
    private let openProbe = RecordingOpenProbe()

    init() {
        let probe = openProbe
        let finalizer = MobileFinalizer(fusion: liveSessions.fusion, isRecordingOpen: { await probe.isOpen($0) })
        self.finalizer = finalizer
        DiagnosticsStore.migrateFromDocuments()
        watchRelay = WatchRelayCoordinator(finalizer: finalizer, liveSessions: liveSessions)
        let box = WeakBox(self)
        probe.bind { prefix in await Self.isRecordingOpen(prefix: prefix, in: box) }
        watchRelay.start(delegate: self)
        didBecomeActive()
        refreshRecordings()
        // 前回の起動で確定し切れなかった収録（落ちた・打ち切られた）を、続きから確定する。
        // まだ小片が届き続けるかもしれないWatchの収録は、途中までを確定しないよう対象から外す
        let relay = watchRelay
        Task { @MainActor in
            let open = await relay.openPrefixes()
            finalizer.recoverAtLaunch(excluding: open)
        }
    }

    /// 収録がまだ開いているか（確定を見送る判断）。マイクで収録中（停止の処理の途中を含む）か、Watchの収録がまだ閉じていない。
    /// 起動時の回復のscanは、その後に開いた収録を知らないので、確定を始める時点でここで確かめる
    @MainActor
    private static func isRecordingOpen(prefix: String, in box: WeakBox<MobileModel>) async -> Bool {
        guard let model = box.value else { return false }
        if model.openMicRecordings.contains(prefix) { return true }
        return await model.watchRelay.openPrefixes().contains(prefix)
    }

    // MARK: - 前面になった時

    /// 起動時と前面になった時に呼ぶ。受け取り箱の小片を回収し、保持期間を過ぎたものを消す
    func didBecomeActive() {
        finalizer.didBecomeActive()
        listening.apply()
        watchRelay.recoverInbox()
        watchRelay.pruneIfDue()
    }

    // MARK: - Indicator

    func indicator(nowMS: Int64) -> IndicatorMessage {
        IndicatorJudge.judge(SourceIndicatorInput(
            history: levelHistory,
            captureState: isRecording ? .recording : .off,
            captureReason: nil,
            recording: isRecording,
            recordingStartedAtMS: recordingStartedAtMS,
            lastTextAtMS: lastTextAtMS,
            nowMS: nowMS
        ))
    }

    /// 停止直後に遅れて届いた通知は、取り込み中ではないので捨てる
    private func handleLevel(atMS: Int64, dbfs: Double) {
        guard isRecording else { return }
        levelHistory.append(atMS: atMS, dbfs: dbfs)
    }

    // MARK: - Watch受信モード

    func setListeningMode(enabled: Bool) {
        listening.setEnabled(enabled)
    }

    // MARK: - Recording

    func startRecording() {
        guard !isRecording else { return }
        lastError = nil
        isRecording = true
        listening.isMicBusy = true
        // 無音再生はそのまま続ける。マイクを開く側が、同じaudio sessionで両立させる（`Recorder.start`の`mixWithOthers`）
        listening.apply()
        let previous = lifecycleTask
        lifecycleTask = Task {
            await previous?.value
            var startingPrefix: String?
            do {
                let preparation = try await self.liveSessions.prepare(locale: MobileLiveSessionFactory.locale)
                for notice in preparation.notices { Diag.log("live: \(notice)") }
                // 準備中に停止が押されたら、マイクを開かずに終える
                guard self.isRecording else { return }
                let box = WeakBox(self)
                // 開始前に届く通知は無いので、ここで履歴を作り直す。失敗したらcatchで元へ戻す
                self.levelHistory = LevelHistory()
                self.lastTextAtMS = nil
                let prefix = self.nextPrefix()
                startingPrefix = prefix
                let started = try await self.recorder.start(
                    mixWithOthers: self.listening.isPlaying,
                    makeLiveSession: { input, direction in
                        try await self.openLiveSession(prefix: prefix, input: input, direction: direction)
                    },
                    onLevel: { atMS, dbfs in
                        Task { @MainActor in
                            box.value?.handleLevel(atMS: atMS, dbfs: dbfs)
                        }
                    }
                )
                // recorder.startが戻ってから数える。開始前に停止が押されていたらマイクを閉じる
                if self.isRecording {
                    self.recordingStartedAtMS = Date().epochMS
                } else {
                    _ = await self.recorder.stop()
                    self.settleInBackground(started)
                }
            } catch {
                if let startingPrefix { self.openMicRecordings.closed(startingPrefix) }
                self.isRecording = false
                self.levelHistory = LevelHistory()
                self.recordingStartedAtMS = nil
                self.lastError = "録音の開始に失敗しました: \(error.localizedDescription)"
                self.listening.isMicBusy = false
                self.listening.apply()
            }
        }
    }

    func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        recordingStartedAtMS = nil
        // 取り込み中でないことを、無音と区別できる欠測として残す
        levelHistory.appendGap(atMS: Date().epochMS)
        let previous = lifecycleTask
        lifecycleTask = Task {
            await previous?.value
            let closed = await self.recorder.stop()
            // マイクを閉じ終えてから、無音再生を再開する（audio sessionを奪い合わない）
            self.listening.isMicBusy = false
            self.listening.apply()
            self.display.clearVolatile()
            self.refreshRecordings()
            if let closed { self.settleInBackground(closed) }
        }
    }

    /// 閉じた収録の閉じる処理（`settled()`）の待ちを、開始・区切り・停止の列（`lifecycleTask`）の外で行う。列の中で待つと、
    /// 次の操作が最大で待ちの上限（5秒）塞がれる。遅れて届いた結果は、閉じた収録の記録へ足され、
    /// 表示は収録のprefixが表示中のものと一致する時だけ上書きされる（`LiveDisplay`）
    private func settleInBackground(_ liveSession: LiveRecordingSession) {
        Task { @MainActor in
            await liveSession.settled()
            self.refreshRecordings()
            // 収録を閉じる処理が済んでから確定する（閉じた収録の`timed.jsonl`への書き込みが、確定の取り込みと重ならないように）
            self.openMicRecordings.closed(liveSession.prefix)
            self.finalizer.enqueue(prefix: liveSession.prefix)
            self.finalizer.retryDeferred()
        }
    }

    /// マイクを止めずに、収録を区切って新しい収録へ移る。生音声は途切れない
    func rotateRecording() {
        guard isRecording else { return }
        let previous = lifecycleTask
        lifecycleTask = Task {
            await previous?.value
            guard self.isRecording else { return }
            var rotatingPrefix: String?
            do {
                let prefix = self.nextPrefix()
                rotatingPrefix = prefix
                let result = try await self.recorder.rotate { input, direction in
                    try await self.openLiveSession(prefix: prefix, input: input, direction: direction)
                }
                self.refreshRecordings()
                self.settleInBackground(result.closed)
            } catch {
                if let rotatingPrefix { self.openMicRecordings.closed(rotatingPrefix) }
                self.lastError = "収録の区切りに失敗しました: \(error.localizedDescription)"
            }
        }
    }

    private func nextPrefix() -> String {
        let prefix = MobileRecordingStore.makePrefix(date: Date(), excluding: lastPrefix)
        lastPrefix = prefix
        return prefix
    }

    /// 新しい収録のライブ処理を始め、表示を新しい収録へ切り替える。切り替えた後は古い収録の遅れた通知が
    /// 届いても、prefixが違うので表示へ混ぜない
    private func openLiveSession(
        prefix: String, input: InputDevice, direction: @escaping @Sendable (Int64, Int64) async -> Direction?
    ) async throws -> LiveRecordingSession {
        // 開く途中の`session.json`の書き込みも、開いている収録として見せる
        openMicRecordings.opened(prefix)
        let liveSession: LiveRecordingSession
        do {
            liveSession = try await liveSessions.open(
                prefix: prefix, source: .mic, owner: settings.ownerName, deviceID: settings.deviceID,
                deviceName: settings.deviceName, input: input, locale: MobileLiveSessionFactory.locale,
                direction: direction)
        } catch {
            openMicRecordings.closed(prefix)
            throw error
        }
        display.begin(prefix: prefix)
        firstVolatile = FirstVolatileMarker()
        let events = liveSession.events
        let box = WeakBox(self)
        Task { @MainActor in
            for await event in events {
                guard let model = box.value else { return }
                model.handle(event, prefix: prefix)
            }
        }
        return liveSession
    }

    private func handle(_ event: LiveRecordingEvent, prefix: String) {
        switch event {
        case .volatile(let source, let text):
            display.setVolatile(text, source: source, prefix: prefix)
            // 閉じた収録の遅れた暫定は、表示と同じく混ぜない（今の収録の「最初」を誤って消費しないため）。
            // Watch収録（`WatchRelayCoordinator.handleLive`）は測らない: 小片がまとめて届くので、表示までの時間が話した時刻と結びつかない
            if prefix == display.displayedPrefix,
                let record = firstVolatile.volatileArrived(text: text, source: source, atMS: Date().epochMS)
            {
                VolatileTrace.record(record, prefix: prefix)
            }
        case .utterance(let utterance):
            if display.apply(utterance).outcome == .added {
                lastTextAtMS = Date().epochMS
                firstVolatile.utteranceAdded(source: utterance.source)
            }
        case .log(let message):
            Diag.log("live: \(message)")
        case .error(let failure):
            if failure.operation.isShownAsErrorOnMobile {
                lastError = failure.message
            } else {
                Diag.log("live: \(failure.message)")
            }
        case .recovered:
            break
        }
    }

    func refreshRecordings() {
        recordings = MobileRecordingStore.entries()
    }
}

extension MobileModel: WatchRelayCoordinatorDelegate {
    func watchRelayChangedRecordings() {
        refreshRecordings()
    }

    func watchRelayFailed(_ message: String) {
        lastError = message
    }
}
