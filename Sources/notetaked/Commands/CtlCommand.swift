import ArgumentParser
import Darwin
import Foundation
import NotetakeCore

/// 画面を介さずにNotetake.appを操作する。メニューを押すとappが前面に出てフォーカスを取るため、
/// 収録の操作はappのUnix domain socket（0600、同じuserのみ）へ1行送って、応答の1行を読む。
/// Distributed Notificationにしないのは、放送でsandboxされたappにも観測され再生されるため（Coreの`AppControlCommand`も参照）
struct Ctl: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ctl",
        abstract: "Control Notetake.app without UI: start | stop | rotate | panel | status"
    )

    enum Action: String, ExpressibleByArgument, CaseIterable {
        case start, stop, rotate, panel, status
    }

    @Argument(help: "start | stop | rotate | panel (send to the app), status (read the state files; the app is not touched)")
    var action: Action

    func run() throws {
        switch action {
        case .status: try printStatus()
        case .start: try send(.start)
        case .stop: try send(.stop)
        case .rotate: try send(.rotate)
        case .panel: try send(.panel)
        }
    }

    private func printStatus() throws {
        let desired = try JSONFile.read(CaptureDesiredState.self, from: CaptureStatePaths.captureDesiredURL)
        let actual = try JSONFile.read(CaptureActualState.self, from: CaptureStatePaths.captureActualURL)
        for line in AppControlStatusReport.lines(desired: desired, actual: actual) {
            print(line)
        }
    }

    private func send(_ command: AppControlCommand) throws {
        let reply: AppControlReply
        do {
            reply = try CtlSocketClient.exchange(
                line: command.rawValue, socketPath: CaptureStatePaths.controlSocketURL.path)
        } catch let error as CtlSocketClient.ClientError {
            FileHandle.standardError.write(Data("\(error.message)\n".utf8))
            throw ExitCode.failure
        }
        switch reply {
        case .ok:
            print(reply.line)
        case .rejected:
            FileHandle.standardError.write(Data("\(reply.line)\n".utf8))
            throw ExitCode.failure
        }
    }
}

/// appのsocketへ1行送り、応答の1行を読む。応答の待ちは3秒で打ち切る
enum CtlSocketClient {
    struct ClientError: Error {
        let message: String
    }

    static func exchange(line: String, socketPath: String) throws -> AppControlReply {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard socketPath.utf8.count < capacity else {
            throw ClientError(message: "socketのpathが長すぎる: \(socketPath)")
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError(message: "socketを作れない: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: socketPath.utf8)
            buffer[socketPath.utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let reason = errno
            if reason == ENOENT || reason == ECONNREFUSED {
                throw ClientError(message: "Notetake.appが動いていない（\(socketPath)に繋げない: \(String(cString: strerror(reason)))）")
            }
            throw ClientError(message: "Notetake.appのsocketに繋げない: \(String(cString: strerror(reason)))")
        }

        let request = Array((line + "\n").utf8)
        let written = request.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == request.count else {
            throw ClientError(message: "命令を送れなかった: \(String(cString: strerror(errno)))")
        }

        var received = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 256)
        while received.count < 1024, !received.contains(0x0A) {
            let count = read(fd, &chunk, chunk.count)
            if count < 0 { throw ClientError(message: "appの応答を待てなかった（命令が実行されたかは分からない）: \(String(cString: strerror(errno)))") }
            if count == 0 { break }
            received.append(contentsOf: chunk[0..<count])
        }
        let text = String(decoding: received, as: UTF8.self)
        guard let reply = AppControlReply(line: String(text.prefix(while: { $0 != "\n" }))) else {
            throw ClientError(message: "appの応答を読めない: \(AppControlCommand.rejectionLabel(line: text))")
        }
        return reply
    }
}
