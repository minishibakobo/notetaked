import Foundation
import NotetakeCore

/// ライブ表示の状態。`LiveDisplay`（Coreのreducer）が返す「変わった部分」に従い、変わった方のstored propertyにだけ代入する。
/// 暫定文（L0）は数百msごとに変わるので、`utterances`へ代入すると、それを読む発話一覧のviewまで毎回描き直される
@MainActor
@Observable
final class LiveDisplayModel {
    private(set) var utterances: [Utterance] = []
    private(set) var volatile: [Source: String] = [:]
    /// 閉じた収録の遅れた再送は、表示中の収録のprefixと照らして混ぜない（iPhoneと同じ`LiveDisplay`）
    @ObservationIgnored private var display = LiveDisplay()

    func apply(status: StatusEvent, previousPrefix: String?) -> LiveDisplay.StatusTransition {
        let transition = display.apply(status: status, previousPrefix: previousPrefix)
        publish(transition.changes)
        return transition
    }

    /// 閉じた収録の遅れた再送は、表示にもL0（volatile）にも触れずに捨てる
    func apply(_ utterance: Utterance) {
        publish(display.apply(utterance).changes)
    }

    /// serveのeventは収録を区別しないので、`prefix`は渡さない
    func setVolatile(_ text: String, source: Source) {
        publish(display.setVolatile(text, source: source))
    }

    /// このMacが取り込んだ発話のうち、指定sourceの最新の終了時刻
    func lastTextAtMS(for source: Source) -> Int64? {
        utterances.filter { $0.source == source }.map(\.end).max()
    }

    private func publish(_ changes: LiveDisplay.Changes) {
        if changes.contains(.utterances) { utterances = display.utterances }
        if changes.contains(.volatile) { volatile = display.volatile }
    }
}
