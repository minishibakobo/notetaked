import Foundation
import NotetakeCore
import NotetakeEngine
import WatchConnectivity

/// `replyHandler`はSendableでないので、MainActorへ渡して呼ぶためのbox。
/// WCSessionのreplyHandlerはどのthreadからも1度だけ呼んでよい
private final class ReplyBox: @unchecked Sendable {
    private let handler: ([String: Any]) -> Void
    init(_ handler: @escaping ([String: Any]) -> Void) { self.handler = handler }
    func send(_ reply: [String: Any]) { handler(reply) }
}

/// WCSessionのdelegate。callbackはバックグラウンドの任意スレッド（WCSessionが内部で使う
/// 非公開のserial queue）から呼ばれ、`actor`にも`@MainActor`にも属さない普通の`NSObject`
/// subclassなので、各メソッドは`nonisolated`相当（isolationを持たない）として振る舞う。
/// 保持する状態はいずれも不変のSendableな値（struct・actor・closure）のみで可変stateを持たないため
/// `@unchecked Sendable`は安全。
final class WatchSessionDelegate: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let store: WatchInboxStore
    private let intake: WatchIntakeQueue
    private let onReceipt: @Sendable (WatchChunkReceipt, String) -> Void
    private let onObs: @Sendable ([WatchObsRecord], String) -> Void
    private let onEnd: @Sendable (WatchRecordingEnd) -> Void
    /// 合図で起こされた時に呼ばれる。background taskを取り終えてから受領時刻（ms）を返す
    private let onWake: @Sendable @MainActor (WatchWakeMessage) -> Int64

    init(
        store: WatchInboxStore,
        intake: WatchIntakeQueue,
        onReceipt: @escaping @Sendable (WatchChunkReceipt, String) -> Void,
        onObs: @escaping @Sendable ([WatchObsRecord], String) -> Void,
        onEnd: @escaping @Sendable (WatchRecordingEnd) -> Void,
        onWake: @escaping @Sendable @MainActor (WatchWakeMessage) -> Int64
    ) {
        self.store = store
        self.intake = intake
        self.onReceipt = onReceipt
        self.onObs = onObs
        self.onEnd = onEnd
        self.onWake = onWake
    }

    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        if let error {
            Diag.log("WatchSessionDelegate: activation failed: \(error)")
        }
    }

    /// iPhoneが複数Watchとのペアリング切り替え中などで一時的に呼ばれる。再開時は通常のcallbackが
    /// 続くので何もしない。
    func sessionDidBecomeInactive(_ session: WCSession) {}

    /// 別のWatchへペアリング先が切り替わった合図。このprocess内の`WCSession.default`を
    /// 引き続き使うため、Appleのドキュメント通り再度activateする。
    func sessionDidDeactivate(_ session: WCSession) {
        WCSession.default.activate()
    }

    /// Watchの合図（`WatchWakeMessage`）。背面のappをこのcallbackで起こす。
    /// background taskを取ってから返事する（返事の前にsuspendされないため）。
    /// 合図として読めない辞書には空で返す
    func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        guard let wake = WatchWakeMessage(message: message) else {
            replyHandler([:])
            return
        }
        let reply = ReplyBox(replyHandler)
        let onWake = self.onWake
        Task { @MainActor in
            let receivedAtMS = onWake(wake)
            reply.send(WatchWakeReply(receivedAtMS: receivedAtMS).message)
        }
    }

    /// 返事を求めない合図も同じ処理で受ける
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let wake = WatchWakeMessage(message: message) else { return }
        let onWake = self.onWake
        Task { @MainActor in
            _ = onWake(wake)
        }
    }

    /// `file.fileURL`はこのcallback内でしか有効でないため、callbackの中で同期的に、音声・sidecar・
    /// 受領記録を書いてから返る。そのあと列へ積む。処理の前にappが落ちても、次の起動・前面化・合図で
    /// 受け取り箱から回収される。metadataが読めない場合は今まで通り捨てる（再送する側の材料が無く復旧不能なため）。
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let fileMetadata: [String: Any] = file.metadata ?? [:]
        switch WatchTransferKind.of(fileMetadata) {
        case .obs:
            saveObsFile(file, metadata: fileMetadata)
            return
        case .end:
            // 印は`metadata`だけで足りる（fileの中身は使わない）
            guard let end = WatchRecordingEnd(metadata: fileMetadata) else {
                Diag.log("WatchSessionDelegate: received end mark with missing/invalid metadata; discarding")
                return
            }
            RelayTrace.record(.fileReceived, device: end.device, session: end.session, index: end.lastIndex, detail: "end")
            onEnd(end)
            return
        case .chunk:
            break
        }
        guard let meta = WatchChunkMetadata(metadata: fileMetadata) else {
            Diag.log("WatchSessionDelegate: received file with missing/invalid metadata; discarding")
            return
        }
        let nowMS = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let entry: WatchInboxEntry
        do {
            entry = try store.save(audioFrom: file.fileURL, metadata: meta, receivedAtMS: nowMS)
        } catch {
            Diag.log("WatchSessionDelegate: failed to save received file: \(error)")
            return
        }
        let receipt = WatchChunkReceipt(metadata: meta, receivedAtMS: nowMS)
        appendReceipt(receipt)
        RelayTrace.record(.fileReceived, device: meta.device, session: meta.session, index: meta.index)
        intake.submit(entry)
        onReceipt(receipt, meta.deviceName)
    }

    /// `device`はWatch由来の文字列なので、directoryの外へ出る名前は受け付けない
    private static func isPlainFileName(_ fileName: String) -> Bool {
        fileName == (fileName as NSString).lastPathComponent && fileName != "." && fileName != ".."
    }

    /// `watch-obs/receipts-<device>.jsonl`（`DiagnosticsStore`）へ受領記録を1行足す。書けなくても小片の保存は続ける
    private func appendReceipt(_ receipt: WatchChunkReceipt) {
        let fileName = "receipts-\(receipt.device).jsonl"
        guard Self.isPlainFileName(fileName) else {
            Diag.log("WatchSessionDelegate: receipt file name is not a plain file name; skipping receipt")
            return
        }
        guard let line = try? receipt.encodedLine() else { return }
        let url = DiagnosticsStore.watchObsDirectory().appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
        } catch {
            Diag.log("WatchSessionDelegate: failed to append receipt: \(error)")
        }
    }

    /// Watchの記録ファイルをcallbackの中で同期的に保存する（戻るとfile.fileURLが消えるため）。
    /// 再送で同じファイルが届くので、同名があれば消してからコピーして冪等にする。
    /// metadataが読めなければ1行logして捨てる。保存できたら中身を読んで`onObs`へ渡す。
    private func saveObsFile(_ file: WCSessionFile, metadata: [String: Any]) {
        guard let meta = WatchObsFileMetadata(metadata: metadata) else {
            Diag.log("WatchSessionDelegate: received obs file with missing/invalid metadata; discarding")
            return
        }
        let fileName: String = meta.fileName
        guard Self.isPlainFileName(fileName) else {
            Diag.log("WatchSessionDelegate: obs file name is not a plain file name; discarding")
            return
        }
        let destination: URL = DiagnosticsStore.watchObsDirectory().appendingPathComponent(fileName)
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: file.fileURL, to: destination)
        } catch {
            Diag.log("WatchSessionDelegate: failed to save obs file \(fileName): \(error)")
            return
        }
        guard let text = try? String(contentsOf: destination, encoding: .utf8) else { return }
        let records = WatchObsRecord.decodeLines(text)
        if !records.isEmpty { onObs(records, meta.device) }
    }
}
