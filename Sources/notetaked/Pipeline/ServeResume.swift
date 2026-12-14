import Foundation
import NotetakeCore

/// serveの再起動で収録を引き継ぐ時の判断
enum ServeResume {
    /// 引き継ぐ収録の`timed.jsonl`の記録。ファイルが無ければnil。
    /// 区切りや開始の直後は、望む状態を先に書き、収録の記録（session / device）は前の収録を閉じ終えてから作る。
    /// その間に落ちると、望む状態が指す収録に`timed.jsonl`がまだ無い。これは引き継ぎの失敗ではなく、
    /// 収録の記録を新しく始める扱いにする（失敗にすると、収録中の取り込みを止めてしまう）。
    /// 読めない・壊れているなど、ほかの失敗は投げる
    static func records(read: @Sendable () async throws -> [Record]) async throws -> [Record]? {
        do {
            return try await read()
        } catch SessionArchiveError.missingTimed {
            return nil
        }
    }
}
