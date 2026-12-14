import Foundation

/// 手動の確定し直しの依頼の印（`refinalize-pending.json`）。依頼を受けた時に置き、確定が成功するか、
/// 利用者が取り消すか、失敗が伝わるまで残す。確定し直しの最中は、前の回の`finalize.json`と確定済みの記録が残り
/// 「一段目が済んだ」と区別できないので、途中で落ちた時に回復が続きを行い、生音声の削除が当たらないよう、この印で見分ける
public struct RefinalizeMarker: Codable, Equatable, Sendable {
    public var speakers: Int?

    public init(speakers: Int?) {
        self.speakers = speakers
    }

    public static func url(captureDirectory: URL) -> URL {
        captureDirectory.appendingPathComponent("refinalize-pending.json")
    }

    public static func write(speakers: Int?, captureDirectory: URL) throws {
        try JSONFile.write(RefinalizeMarker(speakers: speakers), to: url(captureDirectory: captureDirectory))
    }

    /// 印が無ければnil。読めない印は「人数を指定しない確定し直し」として扱う（印があること自体が依頼）
    public static func read(captureDirectory: URL) -> RefinalizeMarker? {
        guard let data = try? Data(contentsOf: url(captureDirectory: captureDirectory)) else { return nil }
        return (try? JSONDecoder().decode(RefinalizeMarker.self, from: data)) ?? RefinalizeMarker(speakers: nil)
    }

    public static func clear(captureDirectory: URL) {
        try? FileManager.default.removeItem(at: url(captureDirectory: captureDirectory))
    }
}
