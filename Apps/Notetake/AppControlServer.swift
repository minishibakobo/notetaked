import Darwin
import Foundation
import NotetakeCore

/// `notetaked ctl`の命令を受けるUnix domain socketのserver。
///
/// Why not: Distributed Notificationは放送で、sandboxされたappを含む全processが観測でき、命令も
/// 命令に添えたtokenも盗んで再生できる。URL schemeはWebのリンクから収録を始められてしまう。
/// socketは0600で作り、接続のたびにpeerのuidを確かめるので、同じuserのprocessしか届かない。
@MainActor
final class AppControlServer {
    enum StartError: Error {
        case pathTooLong(String)
        case occupiedByNonSocket(String)
        case system(String, Int32)
    }

    /// 受けた命令を実行して、応答を返す（mainで呼ばれる）
    typealias Handler = @MainActor @Sendable (AppControlCommand) -> AppControlReply

    private let socketPath: String
    private let handler: Handler
    private var source: DispatchSourceRead?

    init(socketURL: URL = CaptureStatePaths.controlSocketURL, handler: @escaping Handler) {
        self.socketPath = socketURL.path
        self.handler = handler
    }

    /// 古いsocketのpath（socketの時だけ）を消してから、0600で作って待ち受ける
    func start() throws {
        guard source == nil else { return }
        let path = socketPath
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw StartError.pathTooLong(path) }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.removeStaleSocket(at: path)

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw StartError.system("socket", errno) }

        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        // 作った後のchmodでなく、umask(0o177)で0600にする（広い権限のsocketが一瞬でも存在しないように）。
        // umaskはprocess全体の値なので、bindの間だけ変えてすぐ戻す
        let previousMask = umask(0o177)
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindError = errno
        umask(previousMask)
        guard bindResult == 0 else {
            close(listenFD)
            throw StartError.system("bind", bindError)
        }
        guard listen(listenFD, 8) == 0, fcntl(listenFD, F_SETFL, O_NONBLOCK) != -1 else {
            let error = errno
            close(listenFD)
            unlink(path)
            throw StartError.system("listen", error)
        }

        source = Self.makeAcceptSource(listenFD: listenFD, handler: handler)
    }

    /// accept用のsourceを作る。`nonisolated`にしてあるのは、@MainActorのメソッド内で書くとhandlerのclosureが
    /// mainの隔離を引き継ぎ、queue上で呼ばれた時にmainでない実行の検査に落ちる（実行時にtrapする）ため
    private nonisolated static func makeAcceptSource(listenFD: Int32, handler: @escaping Handler) -> DispatchSourceRead {
        let queue = DispatchQueue(label: "notetake.control-socket")
        let source = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        source.setEventHandler {
            let connection = accept(listenFD, nil, nil)
            guard connection >= 0 else { return }
            serve(connection: connection, handler: handler)
        }
        source.setCancelHandler { close(listenFD) }
        source.resume()
        return source
    }

    /// 待ち受けをやめてsocketのpathを消す（appの終了時）
    func stop() {
        source?.cancel()
        source = nil
        unlink(socketPath)
    }

    /// pathがsocketなら消す。socket以外（利用者のファイル）が居たら消さずに失敗する
    private static func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw StartError.occupiedByNonSocket(path) }
        unlink(path)
    }

    // MARK: - 1接続の処理（queue上で直列に行う。読みは1秒で打ち切るので、止まった接続が後続を塞ぎ続けない）

    private nonisolated static func serve(connection: Int32, handler: @escaping Handler) {
        defer { close(connection) }
        // 受け付けたfdがlisten側のO_NONBLOCKを引き継ぐことがあるため、blockingに戻して時間切れで打ち切る
        _ = fcntl(connection, F_SETFL, 0)
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(connection, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            ServeLog.write("control: 他のuidからの接続を閉じた")
            return
        }

        let reply: AppControlReply
        switch readLine(from: connection) {
        case .line(let text):
            if let command = AppControlCommand(line: text) {
                // 受け手のmainが処理し終えるのを待って、結果を応答にする
                reply = DispatchQueue.main.sync { MainActor.assumeIsolated { handler(command) } }
            } else {
                ServeLog.write("control: 認められない入力を捨てた \(AppControlCommand.rejectionLabel(line: text))")
                reply = .unknownCommand
            }
        case .tooLong(let head):
            ServeLog.write("control: 長すぎる入力を捨てた \(AppControlCommand.rejectionLabel(line: head))")
            reply = .lineTooLong
        case .nothing:
            ServeLog.write("control: 入力が無いまま閉じた（または1秒で時間切れ）")
            return
        }
        let bytes = Array((reply.line + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
    }

    private enum ReadResult {
        case line(String)
        case tooLong(head: String)
        case nothing
    }

    /// 改行まで（またはEOFまで）を、上限`maxLineBytes`のbyteだけ読む。上限まで読んでも改行が無ければ`tooLong`
    private nonisolated static func readLine(from fd: Int32) -> ReadResult {
        let limit = AppControlCommand.maxLineBytes
        var collected = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: limit + 1)
        while collected.count <= limit {
            let count = read(fd, &chunk, min(chunk.count, limit + 1 - collected.count))
            if count < 0 { return .nothing }  // 1秒の時間切れ・読み取りの失敗。途中までの入力は命令として扱わない
            if count == 0 { break }
            collected.append(contentsOf: chunk[0..<count])
            if let newline = collected.firstIndex(of: 0x0A) {
                return .line(String(decoding: collected[..<newline], as: UTF8.self))
            }
        }
        if collected.isEmpty { return .nothing }
        if collected.count > limit {
            return .tooLong(head: String(decoding: collected.prefix(limit), as: UTF8.self))
        }
        // EOFで終わった（改行無し）。そこまでを1行として扱う
        return .line(String(decoding: collected, as: UTF8.self))
    }
}
