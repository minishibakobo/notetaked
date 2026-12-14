import Foundation

public protocol WatchChunkFeeding: Sendable {
    func handle(_ entry: WatchInboxEntry) async
}
