import Foundation

public enum Event: Codable, Sendable, Equatable {
    case status(StatusEvent)
    case utterance(Utterance)
    case volatile(source: Source, text: String)
    /// `key`はappが「同じ原因のエラー」を1件にまとめ、`resolved`で消すための印。無い（旧形式）なら一時表示になる
    case error(String, key: String? = nil)
    /// `key`のエラーの原因が治った
    case resolved(key: String)
    case log(String)
    /// pinした入力デバイスが切断され、OS既定入力へフォールバックした
    case inputReset
    case finalizeState(FinalizeStateEvent)
    case finalized(FinalizedEvent)

    enum CodingKeys: String, CodingKey {
        case ev
        case source
        case text
        case message
        case key
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let ev = try container.decode(String.self, forKey: .ev)
        switch ev {
        case "status":
            self = .status(try StatusEvent(from: decoder))
        case "utterance":
            self = .utterance(try Utterance(from: decoder))
        case "volatile":
            let source = try container.decode(Source.self, forKey: .source)
            let text = try container.decode(String.self, forKey: .text)
            self = .volatile(source: source, text: text)
        case "error":
            let message = try container.decode(String.self, forKey: .message)
            self = .error(message, key: try container.decodeIfPresent(String.self, forKey: .key))
        case "resolved":
            self = .resolved(key: try container.decode(String.self, forKey: .key))
        case "log":
            let message = try container.decode(String.self, forKey: .message)
            self = .log(message)
        case "input_reset":
            self = .inputReset
        case "finalize_state":
            self = .finalizeState(try FinalizeStateEvent(from: decoder))
        case "finalized":
            self = .finalized(try FinalizedEvent(from: decoder))
        default:
            throw ControlError.unknownEvent(ev)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .status(let payload):
            try container.encode("status", forKey: .ev)
            try payload.encode(to: encoder)
        case .utterance(let payload):
            try container.encode("utterance", forKey: .ev)
            try payload.encode(to: encoder)
        case .volatile(let source, let text):
            try container.encode("volatile", forKey: .ev)
            try container.encode(source, forKey: .source)
            try container.encode(text, forKey: .text)
        case .error(let message, let key):
            try container.encode("error", forKey: .ev)
            try container.encode(message, forKey: .message)
            try container.encodeIfPresent(key, forKey: .key)
        case .resolved(let key):
            try container.encode("resolved", forKey: .ev)
            try container.encode(key, forKey: .key)
        case .log(let message):
            try container.encode("log", forKey: .ev)
            try container.encode(message, forKey: .message)
        case .inputReset:
            try container.encode("input_reset", forKey: .ev)
        case .finalizeState(let payload):
            try container.encode("finalize_state", forKey: .ev)
            try payload.encode(to: encoder)
        case .finalized(let payload):
            try container.encode("finalized", forKey: .ev)
            try payload.encode(to: encoder)
        }
    }

    public static func decode(line: String) throws -> Event {
        try JSONDecoder().decode(Event.self, from: Data(line.utf8))
    }

    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    /// 送出時刻（epochのミリ秒）を`t`として足した1行。段階ごとの所要時間をログから読めるようにする。
    /// 受け手のdecodeは未知のキーを無視する
    public func encodedLine(atMS: Int64) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(SentEvent(event: self, sentMS: atMS))
        return String(decoding: data, as: UTF8.self)
    }
}

private struct SentEvent: Encodable {
    let event: Event
    let sentMS: Int64

    private enum CodingKeys: String, CodingKey { case t }

    func encode(to encoder: Encoder) throws {
        try event.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sentMS, forKey: .t)
    }
}
