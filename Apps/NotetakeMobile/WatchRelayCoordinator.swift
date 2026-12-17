import Foundation
import NotetakeCore
import NotetakeEngine
import WatchConnectivity

/// `WatchRelayCoordinator`が、収録の一覧とエラー表示を持つ側（`MobileModel`）へ知らせる口
@MainActor
protocol WatchRelayCoordinatorDelegate: AnyObject {
    /// Watchの収録が増えた・閉じた。一覧を読み直す
    func watchRelayChangedRecordings()
    /// 画面へ出すエラー
    func watchRelayFailed(_ message: String)
}

/// Watchの小片をiPhoneの収録にする一連の部品（WCSessionのdelegate・受け取り箱・受け取り箱の列・`WatchRecordingIngest`）を結び、
/// Watchの状態（`WatchStatusTracker`）を組み立てて画面とファイルへ出す。
/// 小片の変換・並べ替え・収録の終わりの判断は`NotetakeEngine`、受け取り箱の回収と保持期間はここから`WatchInboxStore`へ頼む
@MainActor
@Observable
final class WatchRelayCoordinator {
    /// Watchの小片が溜まっている件数がこれ以上なら、ライブの認識を1系統にする
    private nonisolated static let singleBacklog = 3
    private static let tickInterval: Duration = .seconds(60)
    private static let retentionDefaultsKey = "watchRetentionLastRunMS"

    /// iPhoneが組み立てたWatchの状態。小片の受領・記録・ライブの文字・受け取り箱の件数で更新する
    private(set) var watchStatus: WatchStatusSnapshot?
    /// ライブの層で処理中のWatchの収録の数
    private(set) var watchStreams = 0

    @ObservationIgnored weak var delegate: (any WatchRelayCoordinatorDelegate)?
    private let finalizer: MobileFinalizer
    private let liveSessions: MobileLiveSessionFactory
    private let wake: WatchWakeTaskController
    /// 受け取り箱の列は`start`で作る。`wake`は列の残りの数を、列ができる前から問える箱を通して読む
    private let intakeBox = IntakeBox()
    private let inboxStore = WatchInboxStore.standard()
    private var relay: WatchRelay?
    /// Watchの収録をiPhoneの収録として保存する（小片の変換・並べ替え・ライブの層・収録の終わりの判断）
    private var ingest: WatchRecordingIngest?
    /// Watchの小片を1本の列で処理する
    private var intake: WatchIntakeQueue?
    /// 終わりの印が来ないままの収録を、appが動いている間に見張る
    private var tickTask: Task<Void, Never>?
    // `WCSession.delegate`はweak参照のため、こちらで強参照を保持し続ける必要がある
    private var sessionDelegate: WatchSessionDelegate?
    private var tracker = WatchStatusTracker()
    private var deviceNames: [String: String] = [:]

    init(finalizer: MobileFinalizer, liveSessions: MobileLiveSessionFactory) {
        self.finalizer = finalizer
        self.liveSessions = liveSessions
        let intakeBox = intakeBox
        wake = WatchWakeTaskController(intakeBacklog: { intakeBox.backlog })
        if let data = try? Data(contentsOf: DiagnosticsStore.watchStatusURL()),
            let json = String(data: data, encoding: .utf8),
            let saved = try? WatchStatusSnapshot.decode(json: json)
        {
            tracker = WatchStatusTracker(snapshot: saved)
            watchStatus = saved
        }
    }

    private static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("Notetake", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// まだ閉じていないWatchの収録（確定を見送る判断・起動時の回復の除外に使う）
    func openPrefixes() async -> Set<String> {
        await ingest?.openPrefixes() ?? []
    }

    /// Watchの収録を保存する仕組み（`WatchRecordingIngest`）と受け取り箱の列を作り、`WCSession.isSupported()`なら
    /// delegateを登録してactivateする。Watch非対応（実機がWatch非対応、または未ペアリング）の場合も作っておく
    /// （何も受信しないだけで無害）。
    func start(delegate: any WatchRelayCoordinatorDelegate) {
        self.delegate = delegate
        let box = WeakBox(self)
        let store = inboxStore
        let liveSessions = liveSessions
        let outputDirectory = MobileRecordingStore.documentsDirectory()
        let captureRoot = MobileRecordingStore.captureRoot()
        // 受け取り箱の列は`relay`をfeederに作る。`intake`はWatchのライブ処理を始める時に、まとめて届いたか（遅れ）を見る
        let intakeBox = intakeBox
        let ingest = WatchRecordingIngest(
            configuration: .init(
                stateURL: Self.applicationSupportDirectory().appendingPathComponent("watch-recordings.json"),
                captureDirectory: { MobileRecordingStore.captureDirectory(prefix: $0) },
                hasPendingChunks: { store.pendingSessions().contains($0) },
                lateChunkAppended: { prefix in
                    await MainActor.run { box.value?.lateChunkAppended(prefix: prefix) }
                },
                prefixTaken: { prefix in
                    let manager = FileManager.default
                    return manager.fileExists(atPath: captureRoot.appendingPathComponent(prefix).path)
                        || manager.fileExists(
                            atPath: SessionFiles.timedURL(prefix: prefix, directory: outputDirectory).path)
                },
                openLive: { prefix, chunk in
                    let preparation = try await liveSessions.prepare(locale: MobileLiveSessionFactory.locale)
                    // 小片はまとめて届く（実時間より速い）ので、溜まっている時は1系統へ降格して負荷を抑える。
                    // 確定（L3）は2系統のまま
                    let mode: DualLiveRecognizer.Mode =
                        intakeBox.backlog >= Self.singleBacklog ? .single : preparation.mode
                    for notice in preparation.notices { Diag.log("watch live: \(notice)") }
                    let liveSession = try await liveSessions.open(
                        prefix: prefix, source: .watch, platform: .watchos, owner: chunk.owner,
                        deviceID: chunk.device, deviceName: chunk.deviceName,
                        input: InputDevice(name: "Apple Watch", uid: chunk.device, spatial: false),
                        locale: MobileLiveSessionFactory.locale, mode: mode,
                        // 小片が実時間より速く届くので、遅れの判定が成り立たない。確定Sは足さない
                        precise: false, direction: nil)
                    let events = liveSession.events
                    Task { @MainActor in
                        for await event in events { box.value?.handleLive(event) }
                    }
                    return liveSession
                },
                closed: { prefix, liveSession, _ in
                    await MainActor.run { box.value?.recordingClosed(prefix: prefix, liveSession: liveSession) }
                },
                report: { token, outcome in
                    // 受け取り箱の1件は`apply`で消えうるので、計測の記録に使う値を先に読む
                    let meta = store.entry(id: token)?.metadata
                    if WatchRelay.apply(outcome, token: token, store: store) {
                        if let meta {
                            RelayTrace.record(.chunkFed, device: meta.device, session: meta.session, index: meta.index)
                        }
                        Task { @MainActor in box.value?.wake.activity() }
                    }
                    Task { @MainActor in box.value?.refreshInboxCount() }
                },
                log: { Diag.log("watch: \($0)") },
                liveCountChanged: { count in Task { @MainActor in box.value?.watchStreams = count } }))
        self.ingest = ingest
        let relay = WatchRelay(store: store, ingest: ingest)
        self.relay = relay
        let intake = WatchIntakeQueue(feeder: relay)
        intakeBox.intake = intake
        self.intake = intake
        startTick()
        guard WCSession.isSupported() else { return }
        let sessionDelegate = WatchSessionDelegate(
            store: inboxStore,
            intake: intake,
            onReceipt: { receipt, deviceName in
                Task { @MainActor in
                    guard let coordinator = box.value else { return }
                    coordinator.wake.activity()
                    coordinator.deviceNames[receipt.device] = deviceName
                    coordinator.tracker.chunkReceived(receipt, deviceName: deviceName)
                    coordinator.refreshInboxCount()
                    coordinator.statusChanged()
                }
            },
            onObs: { records, device in
                Task { @MainActor in
                    box.value?.obsReceived(records, device: device)
                }
            },
            onEnd: { end in
                Task { await ingest.receive(end: end) }
            },
            onWake: { message in
                // `box.value`は合図の時点で生きている。いなければ受領時刻だけ返す
                box.value?.woke(message) ?? Date().epochMS
            }
        )
        self.sessionDelegate = sessionDelegate
        WCSession.default.delegate = sessionDelegate
        WCSession.default.activate()
    }

    /// 受け取り箱の列を、列より先に作る`WatchRecordingIngest`の設定から参照するための箱
    private final class IntakeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: WatchIntakeQueue?
        var intake: WatchIntakeQueue? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
        var backlog: Int { intake?.backlog ?? 0 }
    }

    /// 終わりの印が来ないままの収録を閉じる確認。受け取り箱の列に小片が残っている間は、まだ届いていないものとして閉じない
    private func startTick() {
        tickTask?.cancel()
        let ingest = ingest
        let intake = intake
        tickTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                if Task.isCancelled { return }
                if (intake?.backlog ?? 0) == 0 { await ingest?.tick() }
            }
        }
    }

    // MARK: - Watchの収録の出来事

    /// Watchの合図で呼ばれる。背面ならbackground taskを取り、受け取り箱を回収する。返す受領時刻は合図への返事に載る
    private func woke(_ message: WatchWakeMessage) -> Int64 {
        let receivedAtMS = wake.woke(message)
        recoverInbox()
        return receivedAtMS
    }

    /// Watchの収録のライブ処理の出来事。発話の本文は画面（Watchの状態の最後の文字）へだけ出し、logへは入れない
    private func handleLive(_ event: LiveRecordingEvent) {
        switch event {
        case .volatile, .recovered:
            break
        case .utterance(let utterance):
            wake.activity()
            tracker.textEmitted(utterance.text, atMS: Date().epochMS)
            statusChanged()
        case .log(let message):
            Diag.log("watch live: \(message)")
        case .error(let failure):
            if failure.operation.isShownAsErrorOnMobile {
                delegate?.watchRelayFailed(failure.message)
            } else {
                Diag.log("watch live: \(failure.message)")
            }
        }
    }

    /// 閉じたWatch収録の生音声へ、遅れて届いた小片を足した後。小片を含めて確定し直す。
    /// 確定が動いている間は`refinalize`が受け付けないので、終わるのを待ってから頼む
    private func lateChunkAppended(prefix: String) {
        delegate?.watchRelayChangedRecordings()
        Task { @MainActor in
            while self.finalizer.isBusy(prefix) { try? await Task.sleep(for: .seconds(2)) }
            self.finalizer.refinalize(prefix: prefix, speakers: nil)
        }
    }

    /// Watchの収録が閉じた（終わりの印の番号までそろった、または最後の小片から30分たった）時。
    /// ライブの合成の残りを待ち終えてから、小片をつないだ全体で確定（L3）する
    private func recordingClosed(prefix: String, liveSession: LiveRecordingSession?) {
        delegate?.watchRelayChangedRecordings()
        Task { @MainActor in
            await liveSession?.settled()
            self.delegate?.watchRelayChangedRecordings()
            self.finalizer.enqueue(prefix: prefix)
            self.finalizer.retryDeferred()
        }
    }

    // MARK: - 受け取り箱の回収と保持期間

    /// 起動時・前面になった時・Watchの合図で呼ぶ。受け取り箱の小片を回収する
    func recoverInbox() {
        guard let intake else { return }
        let store = inboxStore
        let ingest = ingest
        let nowMS = Date().epochMS
        Task.detached {
            _ = store.recover(into: intake, nowMS: nowMS)
            // 回収した小片を処理し終えてから、時間切れの確認をする（未処理の小片が残る収録を、先に閉じないため）
            await intake.drain()
            await ingest?.tick()
        }
        refreshInboxCount()
    }

    /// 受け取り箱の未処理件数をWatchの状態へ反映する
    private func refreshInboxCount() {
        tracker.inboxChanged(pendingCount: inboxStore.pendingCount(), atMS: Date().epochMS)
        statusChanged()
    }

    /// 1日1回まで（判定は`RetentionPolicy.isDue`）。`watch-obs`の記録と受領記録・`relay-trace`の計測の記録で30日を、
    /// `watch-inbox/failed`で7日を過ぎたものを消す（置き場所は`DiagnosticsStore`）
    func pruneIfDue() {
        let nowMS = Date().epochMS
        let last = Int64(UserDefaults.standard.double(forKey: Self.retentionDefaultsKey))
        guard RetentionPolicy.isDue(lastRunMS: last, nowMS: nowMS) else { return }
        UserDefaults.standard.set(Double(nowMS), forKey: Self.retentionDefaultsKey)
        let store = inboxStore
        Task.detached {
            WatchInboxStore.prune(
                directory: DiagnosticsStore.watchObsDirectory(), days: RetentionPolicy.receiptDays,
                nowMS: nowMS, matching: { $0.hasPrefix("receipts-") })
            WatchInboxStore.prune(
                directory: DiagnosticsStore.watchObsDirectory(), days: RetentionPolicy.obsDays,
                nowMS: nowMS, matching: { !$0.hasPrefix("receipts-") })
            WatchInboxStore.prune(
                directory: RelayTrace.directory(), days: RetentionPolicy.obsDays, nowMS: nowMS)
            store.pruneFailed(nowMS: nowMS)
        }
    }

    // MARK: - Watchの状態

    private func obsReceived(_ records: [WatchObsRecord], device: String) {
        // 小片より先に記録が届いても（開始に失敗した時など）、snapshotを作って反映する
        let name = deviceNames[device]
            ?? tracker.snapshot.flatMap { $0.device == device ? $0.deviceName : nil } ?? device
        tracker.obsReceived(records, device: device, deviceName: name)
        statusChanged()
    }

    /// trackerの結果を画面・ファイルへ反映する
    private func statusChanged() {
        watchStatus = tracker.snapshot
        if let snapshot = watchStatus, let json = try? snapshot.encodedJSON() {
            try? Data(json.utf8).write(to: DiagnosticsStore.watchStatusURL(), options: .atomic)
        }
    }
}
