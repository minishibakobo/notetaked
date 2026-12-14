import Foundation

/// ライブ表示（発話の一覧とL0の暫定文）の状態。MacとiPhoneで共有する。収録を閉じた後に遅れて届くL2の再送を、
/// 表示中の収録のprefixと照らして、今の表示へ混ぜずに扱う
public struct LiveDisplay: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        /// 表示中の収録の発話ではないので捨てた
        case rejected
        /// 新しい発話を足した（同じsourceのL0は消える）
        case added
        /// 同じidの発話を上書きした（L2で文が変わった。次の発話のL0を出している最中に届くので、L0は消さない）
        case replaced
    }

    /// 表示の更新で、値が実際に変わった部分。SwiftUIのviewが、暫定文だけが変わった時に発話一覧を描き直さないための印
    public struct Changes: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let utterances = Changes(rawValue: 1 << 0)
        public static let volatile = Changes(rawValue: 1 << 1)
    }

    /// 発話を反映した結果。`outcome`は何が起きたか、`changes`は値が変わった部分
    public struct Applied: Sendable, Equatable {
        public var outcome: Outcome
        public var changes: Changes
    }

    /// `status`を受けた結果。呼び出し側が、音量の読み取りや区切りの時刻を張り直す判断に使う
    public struct StatusTransition: Sendable, Equatable {
        /// 収録が始まった、または区切りでprefixが変わった
        public var isNewRecording: Bool
        /// 直前の収録が完了したとみなせる時のそのprefix（停止、または区切り）
        public var finishedPrefix: String?
        /// この`status`で値が変わった部分
        public var changes: Changes
    }

    public private(set) var utterances: [Utterance] = []
    /// sourceごとのL0（暫定）の文
    public private(set) var volatile: [Source: String] = [:]
    /// 今`utterances`が表している収録のprefix。停止の後も、次の収録が始まるまで残す
    public private(set) var displayedPrefix: String?

    public init() {}

    /// 新しい収録の表示へ切り替える。前の収録の表示は消す
    @discardableResult
    public mutating func begin(prefix: String?) -> Changes {
        var changes: Changes = []
        if !utterances.isEmpty { changes.insert(.utterances) }
        if !volatile.isEmpty { changes.insert(.volatile) }
        displayedPrefix = prefix
        utterances = []
        volatile = [:]
        return changes
    }

    @discardableResult
    public mutating func clearVolatile() -> Changes {
        guard !volatile.isEmpty else { return [] }
        volatile = [:]
        return .volatile
    }

    /// serveの`status`を表示へ反映する。`previousPrefix`は、直前の`status`が伝えた収録のprefix（無ければnil）
    public mutating func apply(status: StatusEvent, previousPrefix: String?) -> StatusTransition {
        let isNewRecording = status.recording && status.prefix != previousPrefix
        var changes: Changes = []
        if isNewRecording { changes.formUnion(begin(prefix: status.prefix)) }
        if !status.recording { changes.formUnion(clearVolatile()) }
        // 停止（!recording）、または区切り（recordingのままprefixが変わった）のいずれかで直前の収録が完了したとみなす
        let finished = (!status.recording || isNewRecording) ? previousPrefix : nil
        return StatusTransition(isNewRecording: isNewRecording, finishedPrefix: finished, changes: changes)
    }

    /// 暫定文。`prefix`を渡した時は、表示中でない収録のものを捨てる（serveのeventは収録を区別しないので渡さない）
    @discardableResult
    public mutating func setVolatile(_ text: String, source: Source, prefix: String? = nil) -> Changes {
        if let prefix, prefix != displayedPrefix { return [] }
        guard volatile[source] != text else { return [] }
        volatile[source] = text
        return .volatile
    }

    @discardableResult
    public mutating func apply(_ utterance: Utterance) -> Applied {
        guard LiveUtterances.accepts(utterance, displayedPrefix: displayedPrefix) else {
            return Applied(outcome: .rejected, changes: [])
        }
        let isNew = !utterances.contains { $0.id == utterance.id }
        var changes: Changes = [.utterances]
        if isNew, volatile[utterance.source] != nil {
            volatile[utterance.source] = nil
            changes.insert(.volatile)
        }
        LiveUtterances.upsert(utterance, into: &utterances)
        return Applied(outcome: isNew ? .added : .replaced, changes: changes)
    }
}
