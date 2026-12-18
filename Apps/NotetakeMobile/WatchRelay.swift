import Foundation
import NotetakeCore
import NotetakeEngine

/// 受け取り箱の小片を1件ずつ受け取り（`WatchIntakeQueue`が1本の列で渡す）、`WatchRecordingIngest`へ渡す。
/// Watchの1回の収録がiPhoneの1つの収録になり、小片は生音声とライブの層（速報SのL1）へ流れる。
/// 受け取り箱の1件をいつ消すかは、`WatchRecordingIngest`が返す結果（`WatchChunkOutcome`）で決める。
/// 小片の変換・並べ替え・収録の終わりの判断は`NotetakeEngine`側にあり、ここは受け取り箱との橋渡しだけ
@available(iOS 26, *)
actor WatchRelay: WatchChunkFeeding {
    private let store: WatchInboxStore
    private let ingest: WatchRecordingIngest

    init(store: WatchInboxStore, ingest: WatchRecordingIngest) {
        self.store = store
        self.ingest = ingest
    }

    /// 受け取り箱の1件を処理する。結果は`apply`が受け取り箱へ反映する
    func handle(_ entry: WatchInboxEntry) async {
        // 音声が無い = 別の経路で処理済み。残ったsidecarだけ片付ける
        guard FileManager.default.fileExists(atPath: store.audioURL(id: entry.id).path) else {
            store.remove(id: entry.id)
            return
        }
        guard let meta = entry.metadata else {
            Diag.log("WatchRelay: inbox entry \(entry.id) has unreadable metadata; discarding")
            store.remove(id: entry.id)
            return
        }
        await ingest.ingest(
            WatchChunkInput(
                token: entry.id, chunk: meta, audioURL: store.audioURL(id: entry.id),
                receivedAtMS: entry.receivedAtMS))
    }

    /// `WatchRecordingIngest`の結果を受け取り箱へ反映する。
    /// 処理できた・捨てる小片は消し、失敗は試行を数えて残し（次の回収で試し直し、使い切れば`failed/`へ移る）、
    /// 環境の事情で始められなかった小片は試行に数えずに残す。
    /// 戻り値は、小片をライブの層へ流せたか（計測の記録と、起きている時間の延長に使う）
    @discardableResult
    static func apply(_ outcome: WatchChunkOutcome, token: String, store: WatchInboxStore) -> Bool {
        switch outcome {
        case .processed:
            store.remove(id: token)
            return true
        case .discarded:
            store.remove(id: token)
        case .failed:
            store.markAttempt(id: token)
        case .retryLater:
            break
        }
        return false
    }
}
