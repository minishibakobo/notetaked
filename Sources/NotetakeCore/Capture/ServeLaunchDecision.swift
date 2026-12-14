/// `ensureDaemon`（保存先・設定が変わった時や、起動の要求のたび）の判定表。
/// 再起動は録音中と、別の再起動の最中には行わず、`deferRestart`で後へ回す（録音の停止・再起動の完了で再び判定する）
public enum ServeLaunchDecision: Equatable, Sendable {
    /// アプリの終了処理中。何もしない（capture-daemonも起こさない）
    case shuttingDown
    /// 保存先が未設定。serveは起動しない
    case noOutputDirectory
    /// 録音中、または再起動の最中。再起動が要ることだけ覚えておく
    case deferRestart
    /// 起動中で、起動時の引数から変わっていない。覚えていた再起動の要求は消す
    case keepRunning
    /// 旧serveを止め（あれば）、今の設定で起動し直す。覚えていた再起動の要求は消す
    case restartNow

    public static func decide(
        isShuttingDown: Bool, hasOutputDirectory: Bool, restartInFlight: Bool,
        isRunningWithCurrentArguments: Bool, isRecording: Bool
    ) -> ServeLaunchDecision {
        if isShuttingDown { return .shuttingDown }
        if !hasOutputDirectory { return .noOutputDirectory }
        if restartInFlight { return .deferRestart }
        if isRunningWithCurrentArguments { return .keepRunning }
        if isRecording { return .deferRestart }
        return .restartNow
    }
}
