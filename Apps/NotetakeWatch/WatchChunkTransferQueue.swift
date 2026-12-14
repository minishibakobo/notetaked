import Foundation
import NotetakeCore
import Observation
import WatchConnectivity

/// 小片と終わりの印の`WCSession.transferFile`の窓口と、`WCSessionDelegate`。
/// 何を送る・消す・送り直すかの判断は`ChunkTransferLedger`（Core）にあり、ここは`ChunkTransferAction`を
/// `WCSession`とfileに対して実行するだけ。
///
/// 並行性: 本体は`@MainActor`。delegateのメソッドは任意のスレッドから呼ばれるため`nonisolated`で実装し、
/// 値だけ取り出して`Task { @MainActor [weak self] in ... }`経由でのみ本体の状態に触れる
@MainActor
@Observable
final class WatchChunkTransferQueue: NSObject {
    /// 画面の「未転送」の数の元。変わると`pendingNames`を読む画面が再評価される
    private var ledger = ChunkTransferLedger()

    /// 転送が終わっていない小片のfile名。起動時に`outstandingFileTransfers`や再送へ載せたものも含む
    var pendingNames: Set<String> { ledger.pendingNames }

    var hasOutstandingTransfers: Bool {
        !WCSession.default.outstandingFileTransfers.isEmpty
    }

    /// 回復が録音中として扱うsession。`WatchRecorder`が渡す
    @ObservationIgnored var activeSession: @MainActor () -> String? = { nil }
    /// 利用者に見せる失敗の文言
    @ObservationIgnored var onError: @MainActor (String) -> Void = { _ in }
    /// 到達できるようになった時。溜まった小片の回復の後で呼ぶ
    @ObservationIgnored var onReachable: @MainActor () -> Void = {}

    @ObservationIgnored private let chunksDirectory: URL
    @ObservationIgnored private let chunkStore: ChunkStore
    @ObservationIgnored private let obsLog: WatchObsLog
    /// 送った小片のfile名 → 転送。`progress`を見て、`didFinish`が来なくても完了を拾う
    @ObservationIgnored private var transfers: [String: WCSessionFileTransfer] = [:]
    @ObservationIgnored private var transferWatcher: Task<Void, Never>?

    init(chunksDirectory: URL, obsLog: WatchObsLog) {
        self.chunksDirectory = chunksDirectory
        self.chunkStore = ChunkStore(directory: chunksDirectory)
        self.obsLog = obsLog
        super.init()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        startTransferWatcher()
    }

    // MARK: - Send

    func queueTransfer(fileURL: URL, metadata: WatchChunkMetadata) {
        guard WCSession.isSupported() else { return }
        perform(ledger.enqueueChunk(fileURL: fileURL, metadata: metadata, isActivated: Self.isActivated))
    }

    /// 収録の終わりの印を、小片と同じ`transferFile`の待ち行列で送る。
    /// iPhoneが近くに無い間は、印も小片と同じく手元に残り、後でまとめて届く
    func sendEndMark(_ end: WatchRecordingEnd) {
        let url = chunksDirectory.appendingPathComponent(end.fileName)
        do {
            try FileManager.default.createDirectory(at: chunksDirectory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: end.metadata, options: [.sortedKeys]).write(
                to: url, options: .atomic)
        } catch {
            onError("終わりの印を書けません: \(error.localizedDescription)")
            return
        }
        queueEndMark(fileURL: url, end: end)
    }

    private func queueEndMark(fileURL: URL, end: WatchRecordingEnd) {
        guard WCSession.isSupported() else { return }
        perform(ledger.enqueueEndMark(fileURL: fileURL, end: end, isActivated: Self.isActivated))
    }

    // MARK: - Recover

    /// diskの小片から再送・確認・破棄を決めて実行する。録音中のsessionの小片は対象にしない
    /// （書きかけを送らない、閉じる途中の小片を二重に送らない）。活性化の前は何もしない
    func recoverChunks() {
        guard WCSession.isSupported(), Self.isActivated else { return }
        var outstanding: [String: WCSessionFileTransfer] = [:]
        for transfer in WCSession.default.outstandingFileTransfers {
            guard WatchTransferKind.of(transfer.file.metadata ?? [:]) == .chunk else { continue }
            outstanding[transfer.file.fileURL.lastPathComponent] = transfer
        }
        for (name, transfer) in transfers { outstanding[name] = transfer }
        // 起動時に残っていた転送も`progress`の見張りの対象にする
        transfers = outstanding
        ledger.adoptOutstanding(names: outstanding.keys)
        chunkStore.recover(
            activeSession: activeSession(),
            outstanding: outstanding,
            transferFile: { url, metadata in self.queueTransfer(fileURL: url, metadata: metadata) },
            record: { record in self.obsLog.record(record) },
            nowMS: Date().epochMS)
        // 破棄した小片を未転送の数から外す
        let directory = chunksDirectory
        ledger.retainPending { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
        transfers = transfers.filter { ledger.pendingNames.contains($0.key) }
        recoverEndMarks()
    }

    /// 送り切れなかった終わりの印（アプリが落ちた・転送が失敗した）を、転送中でないものだけ送り直す。
    /// 録音中のsessionの印は無い（印は停止の後にしか作らない）
    private func recoverEndMarks() {
        guard WCSession.isSupported(), Self.isActivated else { return }
        var outstandingEnds: Set<String> = []
        for transfer in WCSession.default.outstandingFileTransfers
        where WatchTransferKind.of(transfer.file.metadata ?? [:]) == .end {
            outstandingEnds.insert(transfer.file.fileURL.lastPathComponent)
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: chunksDirectory.path)) ?? []
        perform(ledger.endMarksToRecover(directoryFileNames: names, outstandingEndNames: outstandingEnds))
    }

    private func recoverEndMark(named name: String) {
        let url = chunksDirectory.appendingPathComponent(name)
        guard
            let data = try? Data(contentsOf: url),
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let end = WatchRecordingEnd(metadata: object)
        else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        queueEndMark(fileURL: url, end: end)
    }

    // MARK: - Finish

    /// `didFinish`が来ない不具合への備え。送った転送の`progress`が完了なら、成功と同じ後始末をする
    private func startTransferWatcher() {
        transferWatcher = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.reapFinishedTransfers()
            }
        }
    }

    private func reapFinishedTransfers() {
        for (name, transfer) in transfers {
            let progress = transfer.progress
            guard progress.totalUnitCount > 0, progress.isFinished || progress.fractionCompleted >= 1 else { continue }
            let metadata: [String: Any] = transfer.file.metadata ?? [:]
            chunkTransferDidFinish(
                fileURL: transfer.file.fileURL, fileName: name, session: metadata["session"] as? String,
                index: metadata["index"] as? Int, failure: nil)
        }
    }

    /// 小片の転送の完了。`didFinish`と見張りのどちらからも呼ばれる
    private func chunkTransferDidFinish(fileURL: URL, fileName: String, session: String?, index: Int?, failure: String?) {
        transfers.removeValue(forKey: fileName)
        perform(
            ledger.chunkFinished(
                fileURL: fileURL, session: session, index: index, failure: failure, atMS: Date().epochMS))
    }

    // MARK: - Actions

    private func perform(_ actions: [ChunkTransferAction]) {
        for action in actions {
            switch action {
            case .sendChunk(let fileURL, let metadata):
                transfers[fileURL.lastPathComponent] = WCSession.default.transferFile(
                    fileURL, metadata: metadata.metadata)
            case .sendEndMark(let fileURL, let end):
                WCSession.default.transferFile(fileURL, metadata: end.metadata)
            case .cleanupChunk(let fileURL):
                ChunkTransfer.cleanup(fileURL: fileURL)
            case .removeFile(let fileURL):
                try? FileManager.default.removeItem(at: fileURL)
            case .resendOnce(let fileURL):
                // 録音中のsessionの小片でも、完了済みなら送り直す（`recover`は録音中のsessionを対象にしない）
                guard
                    let sidecar = chunkStore.loadSidecar(of: fileURL), sidecar.complete,
                    let metadata = sidecar.metadata,
                    FileManager.default.fileExists(atPath: fileURL.path)
                else {
                    continue
                }
                queueTransfer(fileURL: fileURL, metadata: metadata)
            case .recoverEndMark(let fileName):
                recoverEndMark(named: fileName)
            case .record(let record):
                obsLog.record(record)
            case .reportError(let message):
                onError(message)
            }
        }
    }

    private static var isActivated: Bool {
        WCSession.default.activationState == .activated
    }
}

// MARK: - WCSessionDelegate

extension WatchChunkTransferQueue: WCSessionDelegate {
    /// watchOSで必須のdelegateメソッド。バックグラウンドの任意スレッドから呼ばれるため`nonisolated`。
    /// 活性化できたら、活性化の前に閉じた小片を送り、diskの小片を`recoverChunks()`で見直す
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        let activated: Bool = activationState == .activated
        let failure: String? = error.map { "WCSessionの有効化に失敗しました: \($0.localizedDescription)" }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let failure { self.onError(failure) }
            guard activated else { return }
            self.perform(
                self.ledger.flushDeferredAfterActivation(fileExists: {
                    FileManager.default.fileExists(atPath: $0.path)
                }))
            self.recoverChunks()
        }
    }

    /// `transferFile`の完了通知。小片は`chunkTransferDidFinish`で後始末する（成功なら本体とsidecarを削除、
    /// 失敗ならfileを残して1回だけ個別に送り直す）。記録ファイル（obs）は未転送に数えず、
    /// 成功なら消し、失敗なら残して次の起動の`obsLog.resendLeftovers`に任せる。
    /// どちらも結果を`transferFinished` / `transferFailed`として記録する。
    nonisolated func session(
        _ session: WCSession,
        didFinish fileTransfer: WCSessionFileTransfer,
        error: Error?
    ) {
        let url: URL = fileTransfer.file.fileURL
        let metadata: [String: Any] = fileTransfer.file.metadata ?? [:]
        let kind: WatchTransferKind = WatchTransferKind.of(metadata)
        // metadataは[String: Any]でSendableでないため、Taskへ渡す前にここで値だけ取り出す
        let chunkSession: String? = metadata["session"] as? String
        let chunkIndex: Int? = metadata["index"] as? Int
        let failure: String? = error?.localizedDescription

        switch kind {
        case .obs:
            if failure == nil {
                try? FileManager.default.removeItem(at: url)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.obsLog.record(
                    ChunkTransferLedger.resultRecord(
                        session: nil, index: nil, failure: failure, atMS: Date().epochMS))
            }
        case .end:
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.perform(self.ledger.endMarkFinished(fileURL: url, failure: failure))
            }
        case .chunk:
            Task { @MainActor [weak self] in
                self?.chunkTransferDidFinish(
                    fileURL: url, fileName: url.lastPathComponent, session: chunkSession, index: chunkIndex,
                    failure: failure)
            }
        }
    }

    /// 到達できるようになった時に、溜まった小片を処理させる合図を送る
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor [weak self] in
            self?.onReachable()
        }
    }
}
