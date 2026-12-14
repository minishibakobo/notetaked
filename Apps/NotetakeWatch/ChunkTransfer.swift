import Foundation
import NotetakeCore

/// 転送完了後の後始末。`WCSession`のAPI自体はスレッドセーフなのでactor化不要。
enum ChunkTransfer {
    static func cleanup(fileURL: URL) {
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: ChunkFiles.sidecarURL(for: fileURL))
    }
}
