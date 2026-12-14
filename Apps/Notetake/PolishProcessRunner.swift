import Foundation
import NotetakeCore

/// `notetaked polish <timed.jsonl>`の子process。終了を待ってstderrの末尾を読み、結果だけを呼び出し側へ返す。
/// 多重起動の防止と、結果を状態・エラーへ反映する判断は`AppModel`が持つ
enum PolishProcessRunner {
    enum Outcome {
        case succeeded
        case failed(status: Int32, stderrTail: String)
    }

    /// 起動できなければthrowする。`onFinish`は終了時にmain actorで1度呼ぶ
    @MainActor
    static func start(
        executable: URL, timedPath: String, onFinish: @escaping @MainActor (Outcome) -> Void
    ) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["polish", timedPath]
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        // terminationHandlerは@Sendable。Pipeではなく（Sendableな）FileHandleをcaptureする
        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        process.terminationHandler = { finishedProcess in
            let status = finishedProcess.terminationStatus
            _ = stdoutHandle.readDataToEndOfFile()
            let stderrData = stderrHandle.readDataToEndOfFile()
            Task { @MainActor in
                onFinish(status == 0 ? .succeeded : .failed(status: status, stderrTail: StderrTail.lastLine(of: stderrData)))
            }
        }
        try process.run()
    }
}
