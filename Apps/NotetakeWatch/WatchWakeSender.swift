import Foundation
import NotetakeCore
import WatchConnectivity

/// 小片を閉じたiPhoneを起こす合図（`sendMessage`）の送信と、到達性の判定。
/// 合図の間隔・返事待ちの判断は`WatchWakeGate`（Core）に任せ、ここは`WCSession`を呼んで結果を記録するだけにする。
/// 届かない・返事が無い合図で録音・転送を止めず、失敗を利用者の表示にも出さない
@MainActor
final class WatchWakeSender {
    private var gate = WatchWakeGate()
    private let obsLog: WatchObsLog

    init(obsLog: WatchObsLog) {
        self.obsLog = obsLog
    }

    var isReachableNow: Bool {
        guard WCSession.isSupported() else { return false }
        return WCSession.default.activationState == .activated && WCSession.default.isReachable
    }

    func send(device: String, session: String, index: Int, isReachable: Bool, isFinal: Bool = false) {
        let nowMS = Date().epochMS
        let result =
            isFinal
            ? gate.decideFinal(isReachable: isReachable, nowMS: nowMS)
            : gate.decide(isReachable: isReachable, nowMS: nowMS)
        recordNote(result.note, session: session, index: index, atMS: nowMS)
        guard case .send(let attempt) = result.decision else { return }
        let message = WatchWakeMessage(device: device, session: session, index: index, sentAtMS: nowMS).message
        // handlerは任意のthreadで呼ばれるので`@Sendable`を明示し、値だけ取り出してMainActorへ移る。
        // 返事の中身は読まない（届いたことが分かれば足りる）
        WCSession.default.sendMessage(
            message,
            replyHandler: { @Sendable [weak self] (_: [String: Any]) in
                Task { @MainActor [weak self] in
                    self?.replied(attempt: attempt, session: session, index: index)
                }
            },
            errorHandler: { @Sendable [weak self] (error: Error) in
                let detail: String = error.localizedDescription
                Task { @MainActor [weak self] in
                    self?.failed(attempt: attempt, session: session, index: index, detail: detail)
                }
            })
    }

    /// 後始末の最後の合図。間隔・返事待ちを無視する（`WatchWakeGate.decideFinal`）。
    /// 小片が一度も閉じていない時も、起こすことが目的なので送る（`session`・`index`は参考値）
    func sendFinal(lastClosed: (device: String, session: String, index: Int)?) {
        let last = lastClosed ?? (WatchIdentity.deviceID(), "", 0)
        send(device: last.device, session: last.session, index: last.index, isReachable: isReachableNow, isFinal: true)
    }

    private func replied(attempt: Int, session: String, index: Int) {
        let atMS = Date().epochMS
        recordNote(gate.replied(attempt: attempt, atMS: atMS), session: session, index: index, atMS: atMS)
    }

    private func failed(attempt: Int, session: String, index: Int, detail: String) {
        let atMS = Date().epochMS
        recordNote(
            gate.failed(attempt: attempt, atMS: atMS, detail: detail), session: session, index: index, atMS: atMS)
    }

    private func recordNote(_ note: WatchWakeGate.Note, session: String, index: Int, atMS: Int64) {
        switch note {
        case .none:
            break
        case .firstFailure(let detail):
            obsLog.record(.init(atMS: atMS, event: .wakeFailed, session: session, index: index, detail: detail))
        case .recovered(let failures):
            obsLog.record(
                .init(atMS: atMS, event: .wakeRecovered, session: session, index: index, value: Double(failures)))
        }
    }
}
