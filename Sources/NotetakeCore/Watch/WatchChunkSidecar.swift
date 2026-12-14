import Foundation

/// Watch内だけのsidecarの形式（`<file>.m4a.json`）。未完了の小片を検査で救えるよう、開いた時点から
/// `metadataJSON`を持つ。phase 1aの形式（`WatchChunkMetadata.metadata`そのもののJSON）は完了済みとして読む
public struct WatchChunkSidecar: Codable, Sendable, Equatable {
    public var complete: Bool
    public var session: String
    public var index: Int
    public var openedAtMS: Int64
    public var durationMS: Int64?
    /// `WatchChunkMetadata.encodedJSON()`
    public var metadataJSON: String

    public init(
        complete: Bool, session: String, index: Int, openedAtMS: Int64, durationMS: Int64?, metadataJSON: String
    ) {
        self.complete = complete
        self.session = session
        self.index = index
        self.openedAtMS = openedAtMS
        self.durationMS = durationMS
        self.metadataJSON = metadataJSON
    }

    private enum CodingKeys: String, CodingKey {
        case complete
        case session
        case index
        case openedAtMS = "opened_at_ms"
        case durationMS = "duration_ms"
        case metadataJSON = "metadata_json"
    }

    public static func decode(_ data: Data) -> WatchChunkSidecar? {
        if let sidecar = try? JSONDecoder().decode(WatchChunkSidecar.self, from: data) {
            return sidecar
        }
        guard
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let legacy = WatchChunkMetadata(metadata: object),
            let json = try? legacy.encodedJSON()
        else {
            return nil
        }
        return WatchChunkSidecar(
            complete: true, session: legacy.session, index: legacy.index, openedAtMS: legacy.startAtMS,
            durationMS: legacy.durationMS, metadataJSON: json)
    }

    public var metadata: WatchChunkMetadata? {
        WatchChunkMetadata(json: metadataJSON)
    }

    /// 未完了のsidecarを、読めたframe数で完了にする。`isFinal`は付けない
    public func completedByInspection(frames: Int64) -> WatchChunkSidecar? {
        guard frames >= 1, var meta = metadata, meta.sampleRate > 0 else { return nil }
        let duration = Int64((Double(frames) / meta.sampleRate * 1000).rounded())
        meta.durationMS = duration
        meta.isFinal = nil
        guard let json = try? meta.encodedJSON() else { return nil }
        var done = self
        done.complete = true
        done.durationMS = duration
        done.metadataJSON = json
        return done
    }
}
