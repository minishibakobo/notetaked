import Foundation
import NotetakeCore

/// 前のapp instanceが残した孤児やゾンビの`notetaked serve`を`SIGKILL`する。
/// 殺す対象のpidの選び方は`ServeExitPolicy.orphanPids`（Core）。ここはpgrepと`kill`の実行だけを持つ
enum OrphanServeReaper {
    /// このappのbundle内`notetaked serve`のうち、自分のclient（`ownClientPid`）でないものを`SIGKILL`する。
    /// pgrepが該当なし（終了コード1）を返すのは正常
    static func reap(ownClientPid: Int32?) {
        guard let executable = Bundle.main.notetakedExecutableURL else { return }
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", "\(executable.path) serve"]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        do {
            try pgrep.run()
        } catch {
            ServeLog.write("孤児serveの検索に失敗 (\(error.localizedDescription))")
            return
        }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()
        let pids = ServeExitPolicy.orphanPids(
            pgrepOutput: String(data: output, encoding: .utf8) ?? "", ownClientPid: ownClientPid, selfPid: getpid())
        for pid in pids {
            ServeLog.write("孤児serveをSIGKILL (pid \(pid))")
            kill(pid, SIGKILL)
        }
    }
}
