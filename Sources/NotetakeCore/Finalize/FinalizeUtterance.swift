import Foundation

public struct FinalizeUtterance: Codable, Equatable, Sendable {
    /// 結果ファイルに持たせるため、取り込みを何度行っても同じ発話は同じidになる
    public var id: UUID
    /// 話者分離がsourceの中で付けたid（`S1`）。話者の区間が無ければnil
    public var speaker: String?
    public var start: Int64
    public var end: Int64
    public var text: String
    public var confidence: Double?
    public var levelDBFS: Double
    public var input: InputDevice
    /// 発話の時間範囲で最も長く重なった方位。方位の行が無い収録（Macの収録・旧meta）はnil
    public var direction: Direction?

    enum CodingKeys: String, CodingKey {
        case id
        case speaker
        case start
        case end
        case text
        case confidence
        case levelDBFS = "level_dbfs"
        case input
        case direction
    }

    public init(
        id: UUID, speaker: String?, start: Int64, end: Int64, text: String, confidence: Double?,
        levelDBFS: Double, input: InputDevice, direction: Direction? = nil
    ) {
        self.id = id
        self.speaker = speaker
        self.start = start
        self.end = end
        self.text = text
        self.confidence = confidence
        self.levelDBFS = levelDBFS
        self.input = input
        self.direction = direction
    }
}
