import AppKit
import Foundation
import NotetakeCore

/// serveとcapture-daemonの見張り。5秒ごとに心拍とcapture-daemonの健全性を見て、スリープ復帰を観測する。
/// 何を異常とみなすかは`ServeHealthPolicy`（Core）。ここは観測と、異常の時にsupervisorへ知らせる口だけを持つ
@MainActor
final class ServeHealthWatch {
    /// supervisorが、今の状態を渡す・異常を受け取る口
    struct Hooks {
        let snapshot: @MainActor () -> Snapshot
        let onTick: @MainActor () -> Void
        /// 再起動の予約が途切れていた
        let onSafetyNetRestart: @MainActor () -> Void
        /// serveが応答しない
        let onHung: @MainActor () async -> Void
    }

    struct Snapshot {
        /// アプリ終了処理中は見張らない
        let isShuttingDown: Bool
        let daemonRunning: Bool
        let restartInFlight: Bool
        let restartScheduled: Bool
        let hasServeArguments: Bool
        let startedAt: Date?

        /// 見張りの対象が無い状態（supervisorが既に居ない）
        static let idle = Snapshot(
            isShuttingDown: true, daemonRunning: false, restartInFlight: false, restartScheduled: false,
            hasServeArguments: false, startedAt: nil)
    }

    private let captureSupervisor: CaptureDaemonSupervisor?
    private var lastWakeAt: Date?
    private var wakeObserver: (any NSObjectProtocol)?
    private var task: Task<Void, Never>?

    init(captureSupervisor: CaptureDaemonSupervisor?, hooks: Hooks) {
        self.captureSupervisor = captureSupervisor
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lastWakeAt = Date()
            }
        }
        task = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await self.check(hooks)
            }
        }
    }

    func stop() {
        task?.cancel()
    }

    private func check(_ hooks: Hooks) async {
        guard !hooks.snapshot().isShuttingDown else { return }
        hooks.onTick()
        if ServeHealthPolicy.isInWakeGrace(lastWakeAt: lastWakeAt, now: Date()) { return }
        let state = hooks.snapshot()
        if ServeHealthPolicy.needsSafetyNetRestart(
            daemonRunning: state.daemonRunning, restartInFlight: state.restartInFlight,
            restartScheduled: state.restartScheduled, hasServeArguments: state.hasServeArguments) {
            hooks.onSafetyNetRestart()
        }
        if let captureSupervisor, !captureSupervisor.isHealthy {
            await captureSupervisor.gracefulRestart()
        }
        // capture-daemonの再起動を待つあいだに状態が変わるため、ここで取り直す
        let current = hooks.snapshot()
        let heartbeat = Heartbeat.currentStatus(
            of: CaptureStatePaths.processHeartbeatURL, threshold: ServeHealthPolicy.heartbeatStaleSeconds)
        if ServeHealthPolicy.isServeHung(
            heartbeat: heartbeat, daemonRunning: current.daemonRunning, startedAt: current.startedAt, now: Date()) {
            await hooks.onHung()
        }
    }
}
