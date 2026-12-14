import Foundation

public enum Command: Codable, Sendable, Equatable {
    case start
    case stop
    case renameSpeaker(prefix: String, id: String, name: String)
    case mergeSpeakers(prefix: String, from: String, into: String)
    /// 確定し直す。`speakers`は話者の人数の目標
    case refinalize(prefix: String, speakers: Int?)
    case rotate
    case quit

    enum CodingKeys: String, CodingKey {
        case cmd
        case prefix
        case speaker
        case name
        case from
        case into
        case speakers
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let cmd = try container.decode(String.self, forKey: .cmd)
        switch cmd {
        case "start":
            self = .start
        case "stop":
            self = .stop
        case "rename_speaker":
            self = .renameSpeaker(
                prefix: try container.decode(String.self, forKey: .prefix),
                id: try container.decode(String.self, forKey: .speaker),
                name: try container.decode(String.self, forKey: .name))
        case "merge_speakers":
            self = .mergeSpeakers(
                prefix: try container.decode(String.self, forKey: .prefix),
                from: try container.decode(String.self, forKey: .from),
                into: try container.decode(String.self, forKey: .into))
        case "refinalize":
            self = .refinalize(
                prefix: try container.decode(String.self, forKey: .prefix),
                speakers: try container.decodeIfPresent(Int.self, forKey: .speakers))
        case "rotate":
            self = .rotate
        case "quit":
            self = .quit
        default:
            throw ControlError.unknownCommand(cmd)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .start:
            try container.encode("start", forKey: .cmd)
        case .stop:
            try container.encode("stop", forKey: .cmd)
        case .renameSpeaker(let prefix, let id, let name):
            try container.encode("rename_speaker", forKey: .cmd)
            try container.encode(prefix, forKey: .prefix)
            try container.encode(id, forKey: .speaker)
            try container.encode(name, forKey: .name)
        case .mergeSpeakers(let prefix, let from, let into):
            try container.encode("merge_speakers", forKey: .cmd)
            try container.encode(prefix, forKey: .prefix)
            try container.encode(from, forKey: .from)
            try container.encode(into, forKey: .into)
        case .refinalize(let prefix, let speakers):
            try container.encode("refinalize", forKey: .cmd)
            try container.encode(prefix, forKey: .prefix)
            try container.encodeIfPresent(speakers, forKey: .speakers)
        case .rotate:
            try container.encode("rotate", forKey: .cmd)
        case .quit:
            try container.encode("quit", forKey: .cmd)
        }
    }

    public static func decode(line: String) throws -> Command {
        try JSONDecoder().decode(Command.self, from: Data(line.utf8))
    }

    public func encodedLine() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }
}
