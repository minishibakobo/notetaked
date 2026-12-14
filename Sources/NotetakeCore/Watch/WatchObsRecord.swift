import Foundation

/// Watchの記録の1行（JSON Lines）。`nil`の項目は出さない
public struct WatchObsRecord: Codable, Sendable, Equatable {
    public var atMS: Int64
    public var event: WatchObsEvent
    public var session: String?
    public var index: Int?
    public var detail: String?
    public var value: Double?
    /// 待ち行列の遅れ（ms）。`tapQueue`では深さを`value`、遅れをこれに載せる
    public var lagMS: Int64?
    /// 小片を閉じた時点などの電池残量（0...1）
    public var batteryLevel: Double?
    /// 未知の値は読み込みでnilにする（行は捨てない）
    public var haltReason: WatchHaltReason?
    /// `chunkClosed`の時の`WCSession.isReachable`
    public var isReachable: Bool?

    public init(
        atMS: Int64,
        event: WatchObsEvent,
        session: String? = nil,
        index: Int? = nil,
        detail: String? = nil,
        value: Double? = nil,
        lagMS: Int64? = nil,
        batteryLevel: Double? = nil,
        haltReason: WatchHaltReason? = nil,
        isReachable: Bool? = nil
    ) {
        self.atMS = atMS
        self.event = event
        self.session = session
        self.index = index
        self.detail = detail
        self.value = value
        self.lagMS = lagMS
        self.batteryLevel = batteryLevel
        self.haltReason = haltReason
        self.isReachable = isReachable
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        atMS = try c.decode(Int64.self, forKey: .atMS)
        event = try c.decode(WatchObsEvent.self, forKey: .event)
        session = try c.decodeIfPresent(String.self, forKey: .session)
        index = try c.decodeIfPresent(Int.self, forKey: .index)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        lagMS = try c.decodeIfPresent(Int64.self, forKey: .lagMS)
        batteryLevel = try c.decodeIfPresent(Double.self, forKey: .batteryLevel)
        haltReason = (try c.decodeIfPresent(String.self, forKey: .haltReason)).flatMap(WatchHaltReason.init(rawValue:))
        isReachable = try c.decodeIfPresent(Bool.self, forKey: .isReachable)
    }

    private enum CodingKeys: String, CodingKey {
        case atMS = "at_ms"
        case event
        case session
        case index
        case detail
        case value
        case lagMS = "lag_ms"
        case batteryLevel = "battery_level"
        case haltReason = "halt_reason"
        case isReachable = "is_reachable"
    }

    /// 改行なしの1行。keyの並びは固定
    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    /// 空行・壊れた行・未知の`event`の行は飛ばす
    public static func decodeLines(_ text: String) -> [WatchObsRecord] {
        let decoder = JSONDecoder()
        // Characterの改行判定だとU+2028 / U+0085で割れ、"\r\n"も1文字になる。バイトの"\n"だけで割る
        return text.utf8.split(separator: 0x0A).compactMap { line in
            var bytes = Data(Array(line))
            if bytes.last == 0x0D { bytes.removeLast() }
            return try? decoder.decode(WatchObsRecord.self, from: bytes)
        }
    }
}
