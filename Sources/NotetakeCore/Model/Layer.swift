/// 発話の文がどの段で確定したか。L1は音声認識の確定、L2は2系統の合成後、L3は収録後の確定処理
public enum Layer: String, Codable, Sendable, Equatable {
    case L1, L2, L3
}

/// `layer`が無い旧形式の記録・メッセージをL1として読む。
/// 手書きの`init(from:)`にせず包むのは、全項目の復号を写す羽目になり、項目を足すたびに直し忘れるため
@propertyWrapper
public struct LayerDefaultingToL1: Codable, Sendable, Equatable {
    public var wrappedValue: Layer

    public init(wrappedValue: Layer) {
        self.wrappedValue = wrappedValue
    }

    public init(from decoder: Decoder) throws {
        wrappedValue = try Layer(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try wrappedValue.encode(to: encoder)
    }
}

extension KeyedDecodingContainer {
    public func decode(_ type: LayerDefaultingToL1.Type, forKey key: Key) throws -> LayerDefaultingToL1 {
        try decodeIfPresent(type, forKey: key) ?? LayerDefaultingToL1(wrappedValue: .L1)
    }
}
