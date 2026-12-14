import Foundation

/// 確定処理が付ける印。`pass`が無いsegは収録中の暫定版
public enum SegmentPass: String, Codable, Sendable {
    case final
}

public struct SpeakerTag: Codable, Sendable, Equatable {
    public var local: String?        // 話者分離がsourceの中で付けたid
    public var global: String?       // 話者のid。表示名はspeaker_nameの記録が付ける
    public var embedding: [Float]?   // 話者の声の特徴（256次元）

    public init(local: String? = nil, global: String? = nil, embedding: [Float]? = nil) {
        self.local = local
        self.global = global
        self.embedding = embedding
    }
}

public struct Segment: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var session: String
    public var seq: Int
    public var device: String
    public var deviceName: String     // key: device_name
    public var owner: String          // 話者の既定ラベル。systemは"リモート"
    public var platform: Platform
    public var source: Source
    public var input: InputDevice
    public var start: Int64           // epoch ms（デバイス時計）
    public var end: Int64
    public var text: String
    public var confidence: Double?
    public var levelDBFS: Double?     // key: level_dbfs
    public var speaker: SpeakerTag?
    public var direction: Direction? = nil
    public var clockOffsetMS: Int64   // key: clock_offset_ms、Macが受信時に付与。既定0
    public var receivedAt: Int64?     // key: received_at
    public var pass: SegmentPass?     // 確定版は`final`。暫定版はnil
    public var run: Int?              // 確定版を作った確定処理の回の番号。暫定版はnil
    /// 無ければL1（旧形式）。収録中のsegはL1で、合成後・確定後の文は`revision`が持つ
    @LayerDefaultingToL1 public var layer: Layer = .L1
    /// 収録中のsegだけが持つ、文のrun単位の時間範囲（壁時計のepoch ms。`start` / `end`と同じ時計）。
    /// 収録後の二段目が、1つのライブの文を複数の確定版の境界で切り分けるために使う。無ければ（旧形式・確定版）nil
    public var runs: [TranscriptRun]? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case session
        case seq
        case device
        case deviceName = "device_name"
        case owner
        case platform
        case source
        case input
        case start
        case end
        case text
        case confidence
        case levelDBFS = "level_dbfs"
        case speaker
        case direction
        case clockOffsetMS = "clock_offset_ms"
        case receivedAt = "received_at"
        case pass
        case run
        case layer
        case runs
    }

    public init(
        id: UUID,
        session: String,
        seq: Int,
        device: String,
        deviceName: String,
        owner: String,
        platform: Platform,
        source: Source,
        input: InputDevice,
        start: Int64,
        end: Int64,
        text: String,
        confidence: Double? = nil,
        levelDBFS: Double? = nil,
        speaker: SpeakerTag? = nil,
        direction: Direction? = nil,
        clockOffsetMS: Int64 = 0,
        receivedAt: Int64? = nil,
        pass: SegmentPass? = nil,
        run: Int? = nil,
        layer: Layer = .L1,
        runs: [TranscriptRun]? = nil
    ) {
        self.id = id
        self.session = session
        self.seq = seq
        self.device = device
        self.deviceName = deviceName
        self.owner = owner
        self.platform = platform
        self.source = source
        self.input = input
        self.start = start
        self.end = end
        self.text = text
        self.confidence = confidence
        self.levelDBFS = levelDBFS
        self.speaker = speaker
        self.direction = direction
        self.clockOffsetMS = clockOffsetMS
        self.receivedAt = receivedAt
        self.pass = pass
        self.run = run
        self.layer = layer
        self.runs = runs
    }
}
