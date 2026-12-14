import Foundation
import NotetakeCore

/// Watchの小片を、iPhoneの1つの収録として保存する。
/// 小片を16kHz monoへ変換して生音声（`watch.pcm` / `watch.meta.jsonl`）へ足し、同じ音声をライブの層（L1・L2）へ流す。
/// 収録が終わったら（終わりの印の番号までそろう、または最後の小片から30分）ライブの収録を閉じ、`closed`で知らせる
/// （収録後の確定L3は呼び出し側が、閉じた収録の生音声全体に対して行う）。
///
/// 小片の時刻は、各小片の開始時刻（Watchの時計）をそのまま生音声のanchorにする。小片の間に隙間があれば、
/// anchorの飛びとして残り、発話の壁時計は隙間を保つ。
///
/// 並行性: 公開のメソッドは`AsyncGate`で1本ずつ通す（actorは`await`の間に再入するため）
public actor WatchRecordingIngest {
    public struct Configuration: Sendable {
        /// 収録ごとの状態の保存先（JSON）
        public var stateURL: URL
        public var timeZone: TimeZone
        /// 収録の生音声のdirectory（`<source>.pcm` / `.meta.jsonl`）。閉じた収録へ遅れて届いた小片を足すのに使う
        public var captureDirectory: @Sendable (String) -> URL
        /// その収録（Watchのsession id）の小片が、受け取り箱に未処理で残っているか（環境の事情で残した分を含む）。
        /// 残っている間は、時間切れで閉じない
        public var hasPendingChunks: @Sendable (String) -> Bool
        /// 閉じた収録の生音声へ、遅れて届いた小片を足した時。呼び出し側は、その収録の確定し直しを始める
        public var lateChunkAppended: @Sendable (String) async -> Void
        /// prefixが他で使われているか（出力の`<prefix>.*`や生音声のdirectoryがある）。状態に持つprefixとは別に調べる
        public var prefixTaken: @Sendable (String) -> Bool
        /// 収録のライブ処理を始める。`prefix`は決めたprefix、`chunk`はその収録で最初に届いた小片。
        /// 投げたら`retryLater`にする（認識の資材が無い時など）
        public var openLive: @Sendable (_ prefix: String, _ chunk: WatchChunkMetadata) async throws -> LiveRecordingSession
        /// 収録を閉じた時。`liveSession`は止めた後のライブ処理（再起動で失われていればnil）。
        /// 呼び出し側は、合成の残りを待ち終えてから確定を始める
        public var closed: @Sendable (_ prefix: String, _ liveSession: LiveRecordingSession?, _ reason: WatchRecordingCloseReason) async -> Void
        public var report: @Sendable (_ token: String, _ outcome: WatchChunkOutcome) -> Void
        /// 本文を含めない診断の文
        public var log: @Sendable (String) -> Void
        /// ライブで動いている収録の数が変わった時
        public var liveCountChanged: @Sendable (Int) -> Void
        public var nowMS: @Sendable () -> Int64
        /// 生音声へ書く単位。小片を1秒ずつに分けて流す
        public var sliceSamples: Int
        /// 飛ばした番号の小片を待つ上限
        public var maxPendingAgeMS: Int64
        /// 閉じた収録の状態を残す期間
        public var closedRetentionMS: Int64

        public init(
            stateURL: URL, timeZone: TimeZone = .current,
            captureDirectory: @escaping @Sendable (String) -> URL,
            hasPendingChunks: @escaping @Sendable (String) -> Bool = { _ in false },
            lateChunkAppended: @escaping @Sendable (String) async -> Void = { _ in },
            prefixTaken: @escaping @Sendable (String) -> Bool = { _ in false },
            openLive: @escaping @Sendable (String, WatchChunkMetadata) async throws -> LiveRecordingSession,
            closed: @escaping @Sendable (String, LiveRecordingSession?, WatchRecordingCloseReason) async -> Void = { _, _, _ in },
            report: @escaping @Sendable (String, WatchChunkOutcome) -> Void = { _, _ in },
            log: @escaping @Sendable (String) -> Void = { _ in },
            liveCountChanged: @escaping @Sendable (Int) -> Void = { _ in },
            nowMS: @escaping @Sendable () -> Int64 = { Int64((Date().timeIntervalSince1970 * 1000).rounded()) },
            sliceSamples: Int = CapturePCM.sampleRate, maxPendingAgeMS: Int64 = 120_000,
            closedRetentionMS: Int64 = 30 * 86_400_000
        ) {
            self.stateURL = stateURL
            self.timeZone = timeZone
            self.captureDirectory = captureDirectory
            self.hasPendingChunks = hasPendingChunks
            self.lateChunkAppended = lateChunkAppended
            self.prefixTaken = prefixTaken
            self.openLive = openLive
            self.closed = closed
            self.report = report
            self.log = log
            self.liveCountChanged = liveCountChanged
            self.nowMS = nowMS
            self.sliceSamples = sliceSamples
            self.maxPendingAgeMS = maxPendingAgeMS
            self.closedRetentionMS = closedRetentionMS
        }
    }

    /// ライブで動いている1回の収録。actorの外へ出ない
    private final class Live {
        let liveSession: LiveRecordingSession
        var sequencer: WatchChunkSequencer
        var held: [Int: WatchChunkInput] = [:]

        init(liveSession: LiveRecordingSession, sequencer: WatchChunkSequencer) {
            self.liveSession = liveSession
            self.sequencer = sequencer
        }
    }

    private let configuration: Configuration
    private let gate = AsyncGate()
    private var book: [String: WatchIngestedRecording]
    private var live: [String: Live] = [:]
    /// ライブ処理を始められず、小片を残している収録。同じ失敗のlogを再試行のたびに出さないための印
    private var retrying: Set<String> = []

    public init(configuration: Configuration) {
        self.configuration = configuration
        do {
            book = try JSONFile.read([String: WatchIngestedRecording].self, from: configuration.stateURL) ?? [:]
        } catch {
            configuration.log("Watchの収録の状態を読めません（空から始めます）: \(error)")
            book = [:]
        }
    }

    // MARK: - 問い合わせ

    public func ingested(session: String) -> WatchIngestedRecording? { book[session] }

    /// まだ閉じていない（小片が届き続けるかもしれない）収録のprefix。起動時の回復が確定の対象から外すのに使う
    public func openPrefixes() -> Set<String> {
        Set(book.values.filter { !$0.isClosed }.map(\.prefix))
    }

    // MARK: - 入口

    /// 小片1件を処理する。結果は`configuration.report`へ届く
    public func ingest(_ input: WatchChunkInput) async {
        await gate.run { await self.ingestLocked(input) }
    }

    /// 収録の終わりの印を受け取る。番号までそろっていれば、その場で閉じる
    public func receive(end: WatchRecordingEnd) async {
        await gate.run { await self.receiveLocked(end) }
    }

    /// 時間切れの確認と、順序待ちの小片の流し。appが動いている間は一定の間隔で、起動時にも呼ぶ
    public func tick() async {
        await gate.run { await self.tickLocked() }
    }

    // MARK: - 小片

    private func ingestLocked(_ input: WatchChunkInput) async {
        let meta = input.chunk
        guard let key = await route(input) else { return }
        var state = book[key] ?? makeState(session: key, first: meta)
        if live[key]?.held[meta.index] != nil {
            configuration.report(input.token, .discarded("重複"))
            return
        }
        if state.assembly.orderedIndexes.isEmpty {
            // 終わりの印だけが先に届いて作った状態を、小片の持つ値で埋める
            state.device = meta.device
            state.deviceName = meta.deviceName
            state.owner = meta.owner
        }
        book[key] = state
        save()

        let target: Live
        do {
            target = try await liveFor(session: key, first: meta)
        } catch {
            if retrying.insert(key).inserted {
                configuration.log("Watchの収録（\(state.prefix)）のライブ処理を始められません（小片は残して後で試し直します）: \(error)")
            }
            configuration.report(input.token, .retryLater("\(error)"))
            return
        }
        if retrying.remove(key) != nil { configuration.log("\(state.prefix): ライブ処理を始められました") }

        if meta.index < target.sequencer.nextIndex {
            // 飛ばした後で届いた小片。順番待ちには戻らないので、そのまま足す
            await process(input, key: key, in: target)
        } else {
            target.held[meta.index] = input
            let result = target.sequencer.accept(meta, atMS: input.receivedAtMS)
            if !result.skipped.isEmpty {
                configuration.log("\(state.prefix): 番号\(result.skipped)の小片を待たずに先へ進みます")
            }
            await release(result.ready, key: key, in: target)
        }
        await settle(session: key)
    }

    /// 小片を入れる収録の鍵を決める。重複なら捨て、閉じた収録へ遅れて届いた小片はここで足して、nilを返す。
    /// 閉じた収録の生音声が残っていなければ、その小片は新しいWatchの収録（`<session>~late<n>`）として始める
    private func route(_ input: WatchChunkInput) async -> String? {
        let meta = input.chunk
        var attempt = 0
        while true {
            let key = attempt == 0 ? meta.session : "\(meta.session)~late\(attempt)"
            guard let state = book[key] else { return key }
            if state.assembly.contains(index: meta.index) {
                configuration.report(input.token, .discarded("重複"))
                return nil
            }
            if !state.isClosed { return key }
            let pcm = CaptureSessionPaths.pcmURL(
                sessionDirectory: configuration.captureDirectory(state.prefix), source: .watch)
            if FileManager.default.fileExists(atPath: pcm.path) {
                await appendLate(input, key: key)
                return nil
            }
            configuration.log(
                "\(state.prefix): 閉じた後に小片\(meta.index)が届きましたが、生音声が残っていないため、新しいWatchの収録として保存します")
            attempt += 1
        }
    }

    /// 閉じた収録の生音声へ、遅れて届いた小片を足す。足せたら、呼び出し側がその収録を確定し直す
    private func appendLate(_ input: WatchChunkInput, key: String) async {
        let meta = input.chunk
        guard var state = book[key] else { return }
        let samples: [Float]
        do {
            samples = try WatchChunkAudio.samples(from: input.audioURL)
        } catch {
            configuration.log("小片\(meta.session)/\(meta.index)を読めません: \(error)")
            configuration.report(input.token, .failed("\(error)"))
            return
        }
        guard !samples.isEmpty else {
            configuration.report(input.token, .discarded("空の小片"))
            return
        }
        do {
            let writer = try RawAudioWriter(directory: configuration.captureDirectory(state.prefix), source: .watch)
            defer { writer.close() }
            let before = try writer.checkpoint()
            do {
                var offset = 0
                while offset < samples.count {
                    let end = min(offset + configuration.sliceSamples, samples.count)
                    let startMS = meta.startAtMS + CapturePCM.ms(forSamples: Int64(offset))
                    try writer.write(samples: Array(samples[offset..<end]), bufferStartMS: startMS)
                    offset = end
                }
            } catch {
                try? writer.rollback(to: before)
                throw error
            }
            state.rawCommit = try? writer.checkpoint()
        } catch {
            configuration.log("閉じた収録（\(state.prefix)）へ小片\(meta.index)の生音声を足せません: \(error)")
            configuration.report(input.token, .failed("\(error)"))
            return
        }
        state.assembly.accept(index: meta.index, atMS: configuration.nowMS())
        book[key] = state
        save()
        configuration.log("\(state.prefix): 閉じた後に届いた小片\(meta.index)を生音声へ足しました（確定し直します）")
        configuration.report(input.token, .processed)
        await configuration.lateChunkAppended(state.prefix)
    }

    private func release(_ ready: [WatchChunkMetadata], key: String, in target: Live) async {
        for chunk in ready {
            guard let input = target.held.removeValue(forKey: chunk.index) else { continue }
            await process(input, key: key, in: target)
        }
    }

    /// 小片1件を16kHz monoへ変換し、生音声へ足してライブの層へ流す。
    /// 先頭から1秒ずつに分けるのは、1回のfeedを短く保ち、壁時計の起点を小片の開始時刻から積み上げるため。
    /// 小片の途中で失敗したら、書いた分を小片の先頭へ戻す（再試行で二重に足さない）
    private func process(_ input: WatchChunkInput, key: String, in target: Live) async {
        let meta = input.chunk
        let samples: [Float]
        do {
            samples = try WatchChunkAudio.samples(from: input.audioURL)
        } catch {
            configuration.log("小片\(meta.session)/\(meta.index)を読めません: \(error)")
            configuration.report(input.token, .failed("\(error)"))
            return
        }
        guard !samples.isEmpty else {
            // 空でも番号は届いたものとして数える（そろったかの判断が、空の小片で止まらないように）
            markReceived(meta, key: key, commit: nil)
            configuration.report(input.token, .discarded("空の小片"))
            return
        }
        let before = await target.liveSession.checkpoint()
        var offset = 0
        while offset < samples.count {
            let end = min(offset + configuration.sliceSamples, samples.count)
            let startMS = meta.startAtMS + CapturePCM.ms(forSamples: Int64(offset))
            guard await target.liveSession.feed(samples: Array(samples[offset..<end]), bufferStartMS: startMS) != nil
            else {
                configuration.log("小片\(meta.session)/\(meta.index)の生音声を書けません")
                if let before { await target.liveSession.rollback(to: before) }
                configuration.report(input.token, .failed("生音声を書けません"))
                return
            }
            offset = end
        }
        markReceived(meta, key: key, commit: await target.liveSession.checkpoint())
        configuration.report(input.token, .processed)
    }

    private func markReceived(_ meta: WatchChunkMetadata, key: String, commit: RawAudioCheckpoint?) {
        guard var state = book[key] else { return }
        // 時間切れの起点は、受け取った時刻でなく処理した時刻（受け取り箱に溜まっていた小片を遅れて処理しても、早く閉じない）
        state.assembly.accept(index: meta.index, atMS: configuration.nowMS())
        if let commit { state.rawCommit = commit }
        book[key] = state
        save()
    }

    // MARK: - 終わりの印・時間切れ

    private func receiveLocked(_ end: WatchRecordingEnd) async {
        var state = book[end.session] ?? makeState(session: end.session, first: nil, device: end.device)
        guard !state.isClosed else { return }
        state.assembly.accept(end: end, atMS: configuration.nowMS())
        book[end.session] = state
        save()
        await settle(session: end.session)
    }

    private func tickLocked() async {
        let nowMS = configuration.nowMS()
        for session in Array(book.keys).sorted() {
            guard let state = book[session], !state.isClosed else { continue }
            if let target = live[session] {
                await release(target.sequencer.tick(atMS: nowMS).ready, key: session, in: target)
            }
            await settle(session: session)
        }
        let limit = nowMS - configuration.closedRetentionMS
        let expired = book.filter { ($0.value.closedAtMS ?? Int64.max) < limit }.map(\.key)
        if !expired.isEmpty {
            for session in expired { book[session] = nil }
            save()
        }
    }

    /// そろった・時間切れなら閉じる。時間切れの時は、順番待ちの小片を番号順に流してから閉じる
    private func settle(session: String) async {
        guard let state = book[session], !state.isClosed else { return }
        switch state.assembly.status(nowMS: configuration.nowMS()) {
        case .collecting:
            return
        case .complete:
            await close(session: session, reason: .complete)
        case .timedOut:
            // 受け取り箱に小片が残っている間は、まだ届いていないものとして閉じない
            // （環境の事情で処理を待っている小片を、閉じた後の遅れた小片にしないため）
            if configuration.hasPendingChunks(Self.watchSession(of: session)) { return }
            if let target = live[session] { await release(target.sequencer.flush(), key: session, in: target) }
            await close(session: session, reason: .timedOut)
        }
    }

    private func close(session: String, reason: WatchRecordingCloseReason) async {
        guard var state = book[session], !state.isClosed else { return }
        let liveSession = live.removeValue(forKey: session)?.liveSession
        await liveSession?.stop()
        state.closedAtMS = configuration.nowMS()
        state.closeReason = reason
        book[session] = state
        save()
        configuration.liveCountChanged(live.count)
        guard !state.assembly.orderedIndexes.isEmpty else {
            configuration.log("\(state.prefix): 小片が1つも届かないまま閉じました（確定はしません）")
            return
        }
        let missing = state.assembly.missingIndexes
        configuration.log(
            "\(state.prefix): Watchの収録を閉じました（\(reason.rawValue)、\(state.assembly.orderedIndexes.count)小片"
                + (missing.isEmpty ? "" : "、欠番\(missing)") + "）")
        await configuration.closed(state.prefix, liveSession, reason)
    }

    // MARK: - 状態

    private func liveFor(session: String, first: WatchChunkMetadata) async throws -> Live {
        if let existing = live[session] { return existing }
        guard let state = book[session] else { throw WatchRecordingIngestError.unknownSession(session) }
        let liveSession = try await configuration.openLive(state.prefix, first)
        // 前のprocessが小片の途中で落ちていたら、書きかけの音声を、足し終えた位置まで戻す
        if let commit = state.rawCommit { await liveSession.rollback(to: commit) }
        // 閉じた収録から分かれた収録（`~late`）は、途中の番号から始まるので、最初に届いた小片の番号から流す
        let next = state.assembly.orderedIndexes.last.map { $0 + 1 } ?? (session.contains("~") ? first.index : 0)
        let created = Live(
            liveSession: liveSession,
            sequencer: WatchChunkSequencer(
                maxPending: 3, maxPendingAgeMS: configuration.maxPendingAgeMS, startingAt: next))
        live[session] = created
        configuration.liveCountChanged(live.count)
        return created
    }

    private func makeState(session: String, first: WatchChunkMetadata?, device: String? = nil) -> WatchIngestedRecording {
        let startMS = Int64(session) ?? first?.startAtMS ?? configuration.nowMS()
        let used = Set(book.values.map(\.prefix))
        let prefix = WatchRecordingPrefix.make(startMS: startMS, timeZone: configuration.timeZone) {
            used.contains($0) || configuration.prefixTaken($0)
        }
        let state = WatchIngestedRecording(
            session: session, prefix: prefix, device: first?.device ?? device ?? "", deviceName: first?.deviceName ?? "Apple Watch",
            owner: first?.owner ?? "", assembly: WatchRecordingAssembly(),
            // 最初の小片の途中で落ちても、開き直した時に生音声を先頭へ戻せるように（nilだと戻さず、書きかけが二重になる）
            rawCommit: RawAudioCheckpoint(samples: 0, metaBytes: 0))
        book[session] = state
        return state
    }

    /// 状態の鍵（`<session>`か`<session>~late<n>`）から、Watch側のsession id
    private static func watchSession(of key: String) -> String {
        String(key.prefix { $0 != "~" })
    }

    private func save() {
        do {
            try JSONFile.write(book, to: configuration.stateURL)
        } catch {
            configuration.log("Watchの収録の状態を保存できません: \(error)")
        }
    }
}

public enum WatchRecordingIngestError: Error, Equatable {
    case unknownSession(String)
}
