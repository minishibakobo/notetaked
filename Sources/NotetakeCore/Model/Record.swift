import Foundation


/// 収録の出どころ。peerは、Macへ届いたWatch・iPhoneの発話をまとめていた従来の収録。
/// 今は書かないが、既存の`timed.jsonl`を読めるよう残す
public enum SessionOrigin: String, Codable, Sendable {
    case mac, peer
}

public struct SessionRecord: Codable, Sendable, Equatable {
    public var id: String
    public var started: Int64
    public var owner: String
    /// 無ければmac
    public var origin: SessionOrigin?
    /// 読むだけ。今は書かない
    public var peerDevice: String?    // key: peer_device
    public var peerSession: String?   // key: peer_session

    enum CodingKeys: String, CodingKey {
        case id
        case started
        case owner
        case origin
        case peerDevice = "peer_device"
        case peerSession = "peer_session"
    }

    public init(
        id: String, started: Int64, owner: String,
        origin: SessionOrigin? = nil, peerDevice: String? = nil, peerSession: String? = nil
    ) {
        self.id = id
        self.started = started
        self.owner = owner
        self.origin = origin
        self.peerDevice = peerDevice
        self.peerSession = peerSession
    }
}

public struct DeviceRecord: Codable, Sendable, Equatable {
    public var device: String
    public var deviceName: String     // key: device_name
    public var owner: String
    public var platform: Platform
    public var offsetMS: Int64        // key: offset_ms

    enum CodingKeys: String, CodingKey {
        case device
        case deviceName = "device_name"
        case owner
        case platform
        case offsetMS = "offset_ms"
    }

    public init(device: String, deviceName: String, owner: String, platform: Platform, offsetMS: Int64) {
        self.device = device
        self.deviceName = deviceName
        self.owner = owner
        self.platform = platform
        self.offsetMS = offsetMS
    }
}

public struct SpeakerNameRecord: Codable, Sendable, Equatable {
    public var speaker: String
    public var name: String
    /// 確定版の話者への名前は、どの回の話者かを持つ。無ければ従来の大域idへの名前
    public var run: Int?

    public init(speaker: String, name: String, run: Int? = nil) {
        self.speaker = speaker
        self.name = name
        self.run = run
    }
}

/// 収録の終了。収録の一覧が終了時刻に使う
public struct SessionEndRecord: Codable, Sendable, Equatable {
    public var ended: Int64   // epoch ms

    public init(ended: Int64) {
        self.ended = ended
    }
}

/// 確定処理の結果の取り込みが済んだ印。`device`の`sources`は、この回の確定版に置き換わる
public struct FinalizedRecord: Codable, Sendable, Equatable {
    public var run: Int
    public var device: String
    public var sources: [Source]

    public init(run: Int, device: String, sources: [Source]) {
        self.run = run
        self.device = device
        self.sources = sources
    }
}

/// 確定版の話者`from`を`into`へまとめる
public struct SpeakerMergeRecord: Codable, Sendable, Equatable {
    public var run: Int
    public var from: String
    public var into: String

    public init(run: Int, from: String, into: String) {
        self.run = run
        self.from = from
        self.into = into
    }
}

/// 発話の文の改訂。`segment`の発話の文を`layer`（L2またはL3）の`text`へ差し替える。
/// 同じ発話への改訂が複数ある時は、後に書かれたものが勝つ（L3はL2より後に書く）
public struct RevisionRecord: Codable, Sendable, Equatable {
    public var segment: UUID
    public var layer: Layer
    /// 差し替える文。収録後の二段目で合成を不採用にした改訂はnil（一段目の文のまま）
    public var text: String?
    /// 合成が土台にした候補。`speech` / `dictation` / `mixed`。合成を不採用にした改訂ではnil
    public var basis: String?
    /// 合成を不採用にしてL1の文を残した理由。`unavailable` / `failed` / `rejected` / `dropped` / `skipped`。
    /// case名だけで、可変長の説明は`keptDetail`に分ける（読み手が`kept == "failed"`で判定できるように）
    public var kept: String?
    /// `kept`の補足。`failed`のmodelの説明が持つ。古い収録の`live`（不採用の代わりにライブの文を使った印）は読むだけで、もう書かない
    public var keptDetail: String?

    enum CodingKeys: String, CodingKey {
        case segment
        case layer
        case text
        case basis
        case kept
        case keptDetail = "kept_detail"
    }

    public init(
        segment: UUID, layer: Layer, text: String?, basis: String? = nil, kept: String? = nil,
        keptDetail: String? = nil
    ) {
        self.segment = segment
        self.layer = layer
        self.text = text
        self.basis = basis
        self.kept = kept
        self.keptDetail = keptDetail
    }
}

public enum Record: Codable, Sendable, Equatable {
    case session(SessionRecord)          // t: "session"
    case device(DeviceRecord)            // t: "device"
    case speakerName(SpeakerNameRecord)  // t: "speaker_name"
    case segment(Segment)                // t: "seg"
    case sessionEnd(SessionEndRecord)    // t: "session_end"
    case finalized(FinalizedRecord)      // t: "finalized"
    case speakerMerge(SpeakerMergeRecord)  // t: "speaker_merge"
    case revision(RevisionRecord)        // t: "revision"

    enum CodingKeys: String, CodingKey {
        case t
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .t)
        switch type {
        case "session":
            self = .session(try SessionRecord(from: decoder))
        case "device":
            self = .device(try DeviceRecord(from: decoder))
        case "speaker_name":
            self = .speakerName(try SpeakerNameRecord(from: decoder))
        case "seg":
            self = .segment(try Segment(from: decoder))
        case "session_end":
            self = .sessionEnd(try SessionEndRecord(from: decoder))
        case "finalized":
            self = .finalized(try FinalizedRecord(from: decoder))
        case "speaker_merge":
            self = .speakerMerge(try SpeakerMergeRecord(from: decoder))
        case "revision":
            self = .revision(try RevisionRecord(from: decoder))
        default:
            throw NDJSONError.unknownType(type)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .session(let payload):
            try container.encode("session", forKey: .t)
            try payload.encode(to: encoder)
        case .device(let payload):
            try container.encode("device", forKey: .t)
            try payload.encode(to: encoder)
        case .speakerName(let payload):
            try container.encode("speaker_name", forKey: .t)
            try payload.encode(to: encoder)
        case .segment(let payload):
            try container.encode("seg", forKey: .t)
            try payload.encode(to: encoder)
        case .sessionEnd(let payload):
            try container.encode("session_end", forKey: .t)
            try payload.encode(to: encoder)
        case .finalized(let payload):
            try container.encode("finalized", forKey: .t)
            try payload.encode(to: encoder)
        case .speakerMerge(let payload):
            try container.encode("speaker_merge", forKey: .t)
            try payload.encode(to: encoder)
        case .revision(let payload):
            try container.encode("revision", forKey: .t)
            try payload.encode(to: encoder)
        }
    }
}
