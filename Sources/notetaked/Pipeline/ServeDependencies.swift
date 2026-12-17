#if canImport(Speech)
import Foundation
import NotetakeCore
import NotetakeEngine

// `ServeSession`の差し替え口。テストが偽物を入れる所だけを口にし、本番の実装はこのファイルの末尾にある。

/// serveの出力（stdoutへ1行ずつ書くevent）の送り先
protocol ServeEventSink: Sendable {
    func send(_ event: Event) async
}

extension StdioControl: ServeEventSink {}

/// capture-daemonとやりとりする状態ファイルと、収録の`session.json`
protocol CaptureStateFiles: Sendable {
    func readDesired() throws -> CaptureDesiredState?
    func writeDesired(_ state: CaptureDesiredState) throws
    func readActual() throws -> CaptureActualState?
    func writeSessionInfo(_ info: CaptureSessionInfo, sessionDirectory: URL) throws
    func sessionInfoExists(sessionDirectory: URL) -> Bool
}

/// 収録1回のライブ処理のうち、`ServeSession`が使う分だけ
protocol ServeLiveRecording: Sendable {
    var events: AsyncStream<LiveRecordingEvent> { get }
    func restore(reconciler: Reconciler, seq: Int) async throws
    func begin() async throws
    func stop() async -> LiveFailure?
}

extension LiveRecordingSession: ServeLiveRecording {}

/// 取り込むsourceの指定（`serve --source`）。`ServeSession`だけが持ち、laneの作成へは`makeLanes`の引数で渡す。
/// laneと、望む状態・statusのsourcesが別の値から作られて食い違わないようにする
enum ServeSourceOption: String {
    case mic, system, both

    var sources: [(source: Source, owner: (_ configuredOwner: String) -> String)] {
        switch self {
        case .mic:
            return [(.mic, { $0 })]
        case .system:
            return [(.system, { _ in OwnerLabel.remote })]
        case .both:
            return [(.mic, { $0 }), (.system, { _ in OwnerLabel.remote })]
        }
    }
}

/// 収録ごとのライブ処理の作成。laneの作成の失敗は`prepareRecording`（`.status`の前）、
/// セッションの作成・復元・開始の失敗は`beginLive`（`.status`の後）に出るので、作成は2段に分けてある
protocol ServeLiveFactory: Sendable {
    func makeLanes(
        sourceOption: ServeSourceOption, sessionDirectory: URL, startAtEnd: Bool, glossary: Glossary
    ) async throws -> any ServeLiveLanes
}

/// 作ったlane。前の収録を閉じ終えた後に、`makeSession`でライブ処理にする
protocol ServeLiveLanes: Sendable {
    func makeSession(prefix: String, glossary: Glossary) throws -> any ServeLiveRecording
}

// MARK: - 本番の実装

struct DiskCaptureStateFiles: CaptureStateFiles {
    func readDesired() throws -> CaptureDesiredState? {
        try JSONFile.read(CaptureDesiredState.self, from: CaptureStatePaths.captureDesiredURL)
    }

    func writeDesired(_ state: CaptureDesiredState) throws {
        try JSONFile.write(state, to: CaptureStatePaths.captureDesiredURL)
    }

    func readActual() throws -> CaptureActualState? {
        try JSONFile.read(CaptureActualState.self, from: CaptureStatePaths.captureActualURL)
    }

    func writeSessionInfo(_ info: CaptureSessionInfo, sessionDirectory: URL) throws {
        try JSONFile.write(info, to: CaptureSessionPaths.sessionInfoURL(sessionDirectory: sessionDirectory))
    }

    func sessionInfoExists(sessionDirectory: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: CaptureSessionPaths.sessionInfoURL(sessionDirectory: sessionDirectory).path)
    }
}

/// 生音声はcapture-daemonが書くので、laneは書かずに読む（`.tail`）。
/// micの優先度を先にし（待ち行列）、system音声の発話のownerは相手側にする
@available(macOS 26, iOS 26, *)
struct SystemServeLiveFactory: ServeLiveFactory {
    let outputDirectory: URL
    let owner: String
    let locale: Locale
    let device: DeviceIdentity
    let archive: SessionArchive
    /// 認識の系統。Dの資材を用意できなければ`.single`
    let mode: DualLiveRecognizer.Mode
    /// 端末で1つの合成の入口。serveの寿命で1つなので、区切りの後も直前の発話の文脈が続く。
    /// 呼び出し側が必ず渡す（既定で作ると、別のgateと待ち行列ができてしまう）。
    /// modelが無ければ（Apple Intelligenceが無効）全ての発話を`.kept(.unavailable)`にする
    let fusion: FusionService
    /// 収録を閉じる時に、残った合成を待つ上限。応答しないmodelで、停止や区切りが長引かないようにする
    var drainTimeout: Duration = .seconds(5)

    func makeLanes(
        sourceOption: ServeSourceOption, sessionDirectory: URL, startAtEnd: Bool, glossary: Glossary
    ) async throws -> any ServeLiveLanes {
        var lanes: [SourceLane] = []
        for (source, ownerFor) in sourceOption.sources {
            let transcriber = try await DualLiveRecognizer(locale: locale, glossary: glossary, mode: mode, precise: true)
            lanes.append(
                try SourceLane(
                    configuration: .init(
                        source: source, captureDirectory: sessionDirectory,
                        inputDevice: source == .system ? .system : InputDeviceProbe.current(),
                        inputMode: .tail(
                            pcmURL: CaptureSessionPaths.pcmURL(sessionDirectory: sessionDirectory, source: source),
                            metaURL: CaptureSessionPaths.metaURL(sessionDirectory: sessionDirectory, source: source),
                            startAtEnd: startAtEnd),
                        owner: ownerFor(owner), priority: source == .mic ? .mic : .watch),
                    transcriber: transcriber))
        }
        return SystemServeLiveLanes(factory: self, lanes: lanes)
    }
}

@available(macOS 26, iOS 26, *)
private struct SystemServeLiveLanes: ServeLiveLanes {
    let factory: SystemServeLiveFactory
    let lanes: [SourceLane]

    func makeSession(prefix: String, glossary: Glossary) throws -> any ServeLiveRecording {
        try LiveRecordingSession(
            configuration: .init(
                prefix: prefix, outputDirectory: factory.outputDirectory, platform: .mac,
                deviceID: factory.device.id, deviceName: factory.device.name, owner: factory.owner,
                glossary: glossary, drainTimeout: factory.drainTimeout,
                startedAt: SessionStore.date(fromPrefix: prefix, timeZone: .current)),
            lanes: lanes, archive: factory.archive, fusion: factory.fusion)
    }
}
#endif
