import Foundation

public enum RelayTraceEvent: String, Codable, Sendable {
    case wakeMessage = "wake_message"
    case fileReceived = "file_received"
    case taskBegan = "task_began"
    case taskEnded = "task_ended"
    case taskExpired = "task_expired"
    case chunkFed = "chunk_fed"
    case listeningStarted = "listening_started"
    case listeningStopped = "listening_stopped"
}

/// 実機gate（R1〜R8）の計測の1行（JSON Lines）。`nil`の項目は出さない
public struct RelayTraceRecord: Codable, Sendable, Equatable {
    public var atMS: Int64
    public var event: RelayTraceEvent
    /// `active` / `inactive` / `background`
    public var appState: String?
    public var remainingSeconds: Double?
    public var device: String?
    public var session: String?
    public var index: Int?
    public var seq: Int?
    public var endAtMS: Int64?
    public var detail: String?

    public init(
        atMS: Int64, event: RelayTraceEvent, appState: String? = nil, remainingSeconds: Double? = nil,
        device: String? = nil, session: String? = nil, index: Int? = nil, seq: Int? = nil,
        endAtMS: Int64? = nil, detail: String? = nil
    ) {
        self.atMS = atMS
        self.event = event
        self.appState = appState
        self.remainingSeconds = remainingSeconds
        self.device = device
        self.session = session
        self.index = index
        self.seq = seq
        self.endAtMS = endAtMS
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey {
        case atMS = "at_ms"
        case event
        case appState = "app_state"
        case remainingSeconds = "remaining_s"
        case device, session, index, seq
        case endAtMS = "end_at_ms"
        case detail
    }

    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    /// 空行・壊れた行・未知の`event`の行は飛ばす。`WatchObsRecord.decodeLines`と同じくbyteの`\n`で割る
    public static func decodeLines(_ text: String) -> [RelayTraceRecord] {
        let decoder = JSONDecoder()
        return text.utf8.split(separator: 0x0A).compactMap { line in
            var bytes = Data(Array(line))
            if bytes.last == 0x0D { bytes.removeLast() }
            return try? decoder.decode(RelayTraceRecord.self, from: bytes)
        }
    }
}
