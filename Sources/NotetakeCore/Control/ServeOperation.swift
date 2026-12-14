import Foundation

/// serveが失敗を報告する操作。エラーのkeyと回復の対応を、呼び出し側に分岐を持たせずここで決める
public enum ServeOperation: Equatable, Sendable {
    case desiredState
    case startRecording
    case appendLive
    case liveTranscription(Source)
    case finalize(prefix: String)

    public var errorKey: String {
        switch self {
        case .desiredState: return "desired"
        case .startRecording: return "recording.start"
        case .appendLive: return "archive.live"
        case .liveTranscription(let source): return "live.\(source.rawValue)"
        case .finalize(let prefix): return "final.\(prefix)"
        }
    }

    /// 収録が終わったら、その収録のprocessの失敗は意味を失うので消す。
    /// 収録の開始、確定処理、望む状態は収録の外にあり、止めても治ったとは言えないので入れない
    public static func clearedWhenRecordingStops(sources: [Source]) -> [ServeOperation] {
        sources.map { .liveTranscription($0) } + [.appendLive]
    }
}
