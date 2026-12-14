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
        /// 別のinstanceがそのsocketで待ち受けている（消さずに、こちらは待ち受けない）
        case anotherInstanceServing(String)
        case system(String, Int32)
    }

    /// 受けた命令を実行して、応答を返す（mainで呼ばれる）
    typealias Handler = @MainActor @Sendable (AppControlCommand) -> AppControlReply

    private let socketPath: String
    private let handler: Handler
    private var source: DispatchSourceRead?
    /// 自分がbindしたsocketのinode。`stop()`が、後から作られた別のinstanceのsocketを消さないために使う
    private var ownedIdentity: (device: dev_t, inode: ino_t)?

    init(socketURL: URL = CaptureStatePaths.controlSocketURL, handler: @escaping Handler) {
        self.socketPath = socketURL.path
        self.handler = handler
    }

    /// 古いsocketのpath（socketで、かつ誰も待ち受けていない時だけ）を消してから、0600で作って待ち受ける
    func start() throws {
        guard source == nil else { return }
        let path = socketPath
        guard var address = Self.makeAddress(path: path) else { throw StartError.pathTooLong(path) }

        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.removeStaleSocket(at: path)

        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw StartError.system("socket", errno) }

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

        _ = fcntl(listenFD, F_SETFD, FD_CLOEXEC)
        var created = stat()
        if lstat(path, &created) == 0 { ownedIdentity = (created.st_dev, created.st_ino) }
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
        // pathが自分のbindしたsocketのままの時だけ消す（重なって動いた別のinstanceのsocketを消さない）
        var info = stat()
        if let owned = ownedIdentity, lstat(socketPath, &info) == 0, info.st_dev == owned.device,
            info.st_ino == owned.inode
        {
            unlink(socketPath)
        }
        ownedIdentity = nil
    }

    /// `sun_path`に収まるpathのsockaddr_unを作る。長すぎればnil
    private nonisolated static func makeAddress(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        return address
    }

    /// pathがsocketで、繋がれなければ（誰も待ち受けていなければ）消す。socket以外（利用者のファイル）が居たら
    /// 消さずに失敗する。繋がれたら別のinstanceが動いているので、消さずに失敗する
    private static func removeStaleSocket(at path: String) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFSOCK else { throw StartError.occupiedByNonSocket(path) }
        if isServing(path: path) { throw StartError.anotherInstanceServing(path) }
        unlink(path)
    }

    /// 試しに繋いでみて、待ち受けているprocessが居るか。繋いですぐ閉じる（相手のserverは入力無しで閉じたと見る）
    private static func isServing(path: String) -> Bool {
        guard var address = makeAddress(path: path) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return connected == 0
    }

    // MARK: - 1接続の処理（queue上で直列に行う。読みは1秒で打ち切るので、止まった接続が後続を塞ぎ続けない）

    private nonisolated static func serve(connection: Int32, handler: @escaping Handler) {
        defer { close(connection) }
        // 受け付けたfdがlisten側のO_NONBLOCKを引き継ぐことがあるため、blockingに戻して時間切れで打ち切る
        _ = fcntl(connection, F_SETFL, 0)
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        // 読みの時間切れは`readLine`が残り時間で都度設定する（SO_RCVTIMEOはread1回ごとの時間切れのため）
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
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
            ServeLog.write("control: 入力が無いまま閉じた、または1秒の期限に間に合わなかった")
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

    /// 1命令を読む合計の期限。1byteずつ遅らせて送る相手に、直列のqueueを塞がれ続けないため
    private nonisolated static let readDeadlineNanoseconds: UInt64 = 1_000_000_000

    /// 改行まで（またはEOFまで）を、上限`maxLineBytes`のbyteだけ、合計1秒以内に読む。
    /// 上限まで読んでも改行が無ければ`tooLong`
    private nonisolated static func readLine(from fd: Int32) -> ReadResult {
        let limit = AppControlCommand.maxLineBytes
        let deadline = DispatchTime.now().uptimeNanoseconds + readDeadlineNanoseconds
        var collected = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: limit + 1)
        while collected.count <= limit {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { return .nothing }
            let remaining = deadline - now
            var timeout = timeval(
                tv_sec: Int(remaining / 1_000_000_000), tv_usec: Int32((remaining % 1_000_000_000) / 1_000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let count = read(fd, &chunk, min(chunk.count, limit + 1 - collected.count))
            if count < 0 { return .nothing }  // 時間切れ・読み取りの失敗。途中までの入力は命令として扱わない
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
