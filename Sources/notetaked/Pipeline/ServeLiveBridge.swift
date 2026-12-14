import Foundation
import NotetakeCore
import NotetakeEngine

/// 収録のライブ処理（`LiveRecordingSession`）の出来事を、serveがすること（出力・エラーのkey・回復）へ直す。
/// 失敗と回復の対応は`LiveOperation.serveOperation`が持ち、ここでは本文を足さない
enum ServeLiveAction: Equatable {
    /// 画面の出力へそのまま送る
    case send(Event)
    /// keyを付けてエラーを伝える
    case fail(ServeOperation, String)
    /// そのkeyのエラーが治った
    case recovered(ServeOperation)
}

enum ServeLiveBridge {
    /// `prefix`は出来事を出した収録、`currentPrefix`は今の収録中の収録。
    /// 閉じた（または区切りで入れ替わった）収録の暫定文（L0）は、新しい収録の表示へ送らない。
    /// 画面は旧収録の確定した発話を弾くので、暫定文を消す機会が無く、残り続ける
    static func action(for event: LiveRecordingEvent, prefix: String, currentPrefix: String?) -> ServeLiveAction? {
        switch event {
        case .volatile(let source, let text):
            guard prefix == currentPrefix else { return nil }
            return .send(.volatile(source: source, text: text))
        case .utterance(let utterance):
            return .send(.utterance(utterance))
        case .log(let message):
            return .send(.log(message))
        case .error(let failure):
            // 収録を閉じる時の失敗は、`LiveRecordingSession.stop()`の戻りで確定の失敗として伝える（順序を保つため）
            if failure.operation == .endRecording { return nil }
            // keyの対応が無い失敗（生音声はdaemonが書くので、serveには出ない）も、握りつぶさずlogへ出す
            guard let operation = failure.operation.serveOperation else { return .send(.log(failure.message)) }
            return .fail(operation, failure.message)
        case .recovered(let operation):
            return operation.serveOperation.map { .recovered($0) }
        }
    }
}
