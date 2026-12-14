import Foundation
import NotetakeCore

/// Watchの1回の収録（Watch側のsession id）が、iPhoneの1つの収録のどれにあたるか。再起動をまたいで残す
public struct WatchIngestedRecording: Codable, Sendable, Equatable {
    public var session: String
    public var prefix: String
    public var device: String
    public var deviceName: String
    public var owner: String
    public var assembly: WatchRecordingAssembly
    /// 小片を1つ足し終えた時の生音声の位置。書き手が小片の途中で落ちても、ここまで戻してから続ける
    public var rawCommit: RawAudioCheckpoint?
    public var closedAtMS: Int64?
    public var closeReason: WatchRecordingCloseReason?

    public var isClosed: Bool { closedAtMS != nil }
}
