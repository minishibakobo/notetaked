import Foundation

/// serveがcapture-daemonへ伝える望む状態（`capture-desired.json`）。収録中でなければ`recording`がnil
public struct CaptureDesiredState: Codable, Equatable, Sendable {
    public struct Recording: Codable, Equatable, Sendable {
        public var prefix: String
        /// 生音声ディレクトリの絶対path
        public var directory: String

        public init(prefix: String, directory: String) {
            self.prefix = prefix
            self.directory = directory
        }
    }

    public static let stopped = CaptureDesiredState(recording: nil, sources: [], pinnedInputUID: nil)

    public var recording: Recording?
    public var sources: [Source]
    /// micを固定する入力機器のUID。nilなら既定の入力を使う
    public var pinnedInputUID: String?

    enum CodingKeys: String, CodingKey {
        case recording
        case sources
        case pinnedInputUID = "pinned_input_uid"
    }

    public init(recording: Recording?, sources: [Source], pinnedInputUID: String?) {
        self.recording = recording
        self.sources = sources
        self.pinnedInputUID = pinnedInputUID
    }
}
