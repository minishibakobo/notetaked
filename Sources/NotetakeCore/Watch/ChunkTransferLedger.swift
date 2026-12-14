import Foundation

/// `ChunkTransferLedger`が呼び出し側（Watchの転送の窓口）へ頼む作業。判断はledgerが済ませてあり、
/// 呼び出し側はfileと`WCSession`を操作するだけにする
public enum ChunkTransferAction: Sendable, Equatable {
    /// 小片を`transferFile`へ載せる
    case sendChunk(fileURL: URL, metadata: WatchChunkMetadata)
    /// 終わりの印を`transferFile`へ載せる
    case sendEndMark(fileURL: URL, end: WatchRecordingEnd)
    /// 転送を終えた小片の後始末（本体とsidecarを消す）
    case cleanupChunk(fileURL: URL)
    /// 終わりの印のfileを消す
    case removeFile(fileURL: URL)
    /// 失敗した小片の個別の再送。sidecarが完了で本体が残っている時だけ送る確認は呼び出し側がする
    case resendOnce(fileURL: URL)
    /// diskに残っていて転送中でない終わりの印。読み直して送り直す（読めなければ消す）のは呼び出し側がする
    case recoverEndMark(fileName: String)
    case record(WatchObsRecord)
    case reportError(String)
}

/// Watchの小片と終わりの印の転送の帳簿。未転送の名前・1回だけの再送・活性化待ちの積み残しを持ち、
/// 出来事（閉じた・完了した・活性化した）を受けて`ChunkTransferAction`の列を返す。`WatchConnectivity`には触れない
public struct ChunkTransferLedger: Sendable {
    private struct DeferredChunk: Sendable {
        let fileURL: URL
        let metadata: WatchChunkMetadata
    }

    private struct DeferredEndMark: Sendable {
        let fileURL: URL
        let end: WatchRecordingEnd
    }

    /// 転送が終わっていない小片のfile名。完了は、ここから取り除けた時だけ記録する
    public private(set) var pendingNames: Set<String> = []
    /// 失敗して1回だけ個別に送り直した小片。2回目以降の失敗の再送は`isReachable`の変化か回復に任せる
    private var retriedNames: Set<String> = []
    /// 終わりの印のfile名。送る前の（活性化待ち・転送中の）ものを回復が二重に送らないために持つ
    private var pendingEndNames: Set<String> = []
    private var deferredChunks: [DeferredChunk] = []
    private var deferredEndMarks: [DeferredEndMark] = []

    public init() {}

    /// 小片を閉じた・再送する時。活性化の前なら積み残して、活性化の後の`flushDeferredAfterActivation`で送る
    public mutating func enqueueChunk(
        fileURL: URL, metadata: WatchChunkMetadata, isActivated: Bool
    ) -> [ChunkTransferAction] {
        pendingNames.insert(fileURL.lastPathComponent)
        guard isActivated else {
            deferredChunks.append(DeferredChunk(fileURL: fileURL, metadata: metadata))
            return []
        }
        return [.sendChunk(fileURL: fileURL, metadata: metadata)]
    }

    public mutating func enqueueEndMark(
        fileURL: URL, end: WatchRecordingEnd, isActivated: Bool
    ) -> [ChunkTransferAction] {
        pendingEndNames.insert(fileURL.lastPathComponent)
        guard isActivated else {
            deferredEndMarks.append(DeferredEndMark(fileURL: fileURL, end: end))
            return []
        }
        return [.sendEndMark(fileURL: fileURL, end: end)]
    }

    /// 小片の転送の完了。`didFinish`と進捗の見張りのどちらからも呼ばれ、成功は未転送の名前から
    /// 取り除けた方だけが記録する。失敗は記録して、1回だけ個別の再送を頼む
    public mutating func chunkFinished(
        fileURL: URL, session: String?, index: Int?, failure: String?, atMS: Int64
    ) -> [ChunkTransferAction] {
        let name = fileURL.lastPathComponent
        guard let failure else {
            var actions: [ChunkTransferAction] = [.cleanupChunk(fileURL: fileURL)]
            retriedNames.remove(name)
            if pendingNames.remove(name) != nil {
                actions.append(
                    .record(Self.resultRecord(session: session, index: index, failure: nil, atMS: atMS)))
            }
            return actions
        }
        var actions: [ChunkTransferAction] = [
            .reportError("小片の転送に失敗しました: \(failure)"),
            .record(Self.resultRecord(session: session, index: index, failure: failure, atMS: atMS)),
        ]
        if retriedNames.insert(name).inserted {
            actions.append(.resendOnce(fileURL: fileURL))
        }
        return actions
    }

    /// 終わりの印の転送の完了。成功なら消す。失敗なら残し、次の回復が送り直す
    public mutating func endMarkFinished(fileURL: URL, failure: String?) -> [ChunkTransferAction] {
        pendingEndNames.remove(fileURL.lastPathComponent)
        guard let failure else { return [.removeFile(fileURL: fileURL)] }
        return [.reportError("終わりの印の転送に失敗しました: \(failure)")]
    }

    /// 転送の結果の記録。記録ファイル（obs）の転送の結果も同じ形で書く
    public static func resultRecord(
        session: String?, index: Int?, failure: String?, atMS: Int64
    ) -> WatchObsRecord {
        WatchObsRecord(
            atMS: atMS, event: failure == nil ? .transferFinished : .transferFailed,
            session: session, index: index, detail: failure)
    }

    /// 起動時に`WCSession`へ残っていた転送を、未転送に数える
    public mutating func adoptOutstanding(names: some Collection<String>) {
        pendingNames.formUnion(names)
    }

    /// 回復で破棄した小片（diskに無いもの）を、未転送から外す
    public mutating func retainPending(where exists: (String) -> Bool) {
        pendingNames = pendingNames.filter(exists)
    }

    /// diskの`.endmark`のうち、積み残し・転送中の印を除いたもの（二重に送らない）
    public func endMarksToRecover(
        directoryFileNames: [String], outstandingEndNames: Set<String>
    ) -> [ChunkTransferAction] {
        let inFlight = pendingEndNames.union(outstandingEndNames)
        return directoryFileNames
            .filter { $0.hasSuffix(".endmark") && !inFlight.contains($0) }
            .map { .recoverEndMark(fileName: $0) }
    }

    /// 活性化の後、活性化の前に積んだ小片と印を送る。fileが消えていたものは捨てる
    public mutating func flushDeferredAfterActivation(
        fileExists: (URL) -> Bool
    ) -> [ChunkTransferAction] {
        var actions: [ChunkTransferAction] = []
        let chunks = deferredChunks
        deferredChunks = []
        for item in chunks where fileExists(item.fileURL) {
            actions += enqueueChunk(fileURL: item.fileURL, metadata: item.metadata, isActivated: true)
        }
        let ends = deferredEndMarks
        deferredEndMarks = []
        for item in ends where fileExists(item.fileURL) {
            pendingEndNames.remove(item.fileURL.lastPathComponent)
            actions += enqueueEndMark(fileURL: item.fileURL, end: item.end, isActivated: true)
        }
        return actions
    }
}
