import Foundation
import NotetakeCore
import NotetakeEngine

enum FinalizeQueueError: Error, CustomStringConvertible {
    case rawAudioMissing(String)

    var description: String {
        switch self {
        case .rawAudioMissing(let prefix):
            return "\(prefix)の生音声が残っていません"
        }
    }
}

/// 確定処理の順番待ちと、結果の取り込み。収録ごとに1本ずつ、`notetaked finalize`を子processとして走らせる。
/// 状態が変わるたびに`finalize_state` eventを、取り込みのたびに`finalized` eventを送る
actor FinalizeQueue {
    struct Dependencies: Sendable {
        var archive: SessionArchive
        /// このMacのdevice id。確定済みの回を、このMacの`finalized`の記録で数える
        var deviceID: String
        /// 生音声の親ディレクトリ（`notetake-capture`の親）
        var rawBase: URL
        /// 子processを走らせ、stderrの行を`onLine`へ渡す。失敗はthrowする
        var runChild:
            @Sendable (
                _ sessionDirectory: URL, _ run: Int, _ speakers: Int?, _ onLine: @escaping @Sendable (String) -> Void
            ) async throws -> Void
        var readActual: @Sendable () -> CaptureActualState?
        var now: @Sendable () -> Date
        var sleep: @Sendable (TimeInterval) async throws -> Void
        var emit: @Sendable (Event) async -> Void
        /// 端末で1つの合成の入口。serveが1つ作り、ライブの合成と二段目がmodelとgateを共有する。
        /// 呼び出し側が必ず渡す（既定で作ると、別のgateと待ち行列ができてしまう）。
        /// modelが無ければ（Apple Intelligenceが無効）modelを呼ばず、全行を`.kept(.unavailable)`にする
        var fusion: FusionService
        /// 合成へ渡す用語集。収録のownerの名前は、ここへ足して渡す
        var glossary: @Sendable () -> Glossary = { Glossary() }
        /// 合成1件の待ち
        var fusionTimeout: Duration = .seconds(10)
    }

    private let dependencies: Dependencies
    private var queue = FinalizeJobQueue()
    private var states: [String: FinalizeStateEvent] = [:]
    private var retryTimers: [String: Task<Void, Never>] = [:]
    private var worker: Task<Void, Never>?
    /// 実行中の二段目。userの確定し直しが優先で、その収録の二段目はここから取り消す
    private var fusionTask: (prefix: String, task: Task<Void, Never>)?
    private var lastProgressPercent: [String: Int] = [:]
    private var lastFusionPercent: [String: Int] = [:]
    private var shuttingDown = false
    /// keyを付けて伝えたエラーと、回復の時に送る`resolved`の判断。keyの対応はCoreの`ServeOperation`が持つ
    private var errors = ServeErrorReporter()

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// 二段目のmodelが使えるか。起動時の回復が、`.kept(.unavailable)`の行を合成し直すかの判断に使う
    func fusionAvailable() async -> Bool {
        await dependencies.fusion.modelAvailable()
    }

    func state(of prefix: String) -> FinalizeStateEvent? {
        states[prefix]
    }

    // MARK: - 入口

    /// 順番待ちへ入れる。既に順番待ちか実行中なら何もしない。手動の確定し直しは、自動の再試行の待ちを取り消す
    func enqueue(_ job: FinalizeJob) async {
        guard !shuttingDown else { return }
        if job.manual {
            retryTimers.removeValue(forKey: job.prefix)?.cancel()
            // 二段目は所要時間に上限が無いので、userの確定し直しを待たせない。確定し直しの一段目が終われば
            // 二段目は改めて積まれ、`candidates.jsonl`の済んだ行は引き継がれる
            if queue.running?.kind == .fuseOnly, queue.running?.prefix == job.prefix { fusionTask?.task.cancel() }
        }
        guard queue.enqueue(job) == .accepted else {
            if job.manual {
                await dependencies.emit(.error(ServeMessage.alreadyQueued(prefix: job.prefix)))
            }
            return
        }
        // 積んだ時に戻す。積めなかった（実行中・待ち）時は、その仕事の開始前の値を壊さないよう触れない
        if job.manual {
            FinalizeFailurePolicy.manualRequested(
                sessionDirectory: CaptureSessionPaths.sessionDirectory(
                    prefix: job.prefix, baseTemporaryDirectory: dependencies.rawBase))
        }
        // 二段目の順番待ちの間も、一段目の確定は済んでいるので`確定待ち`にしない
        if job.kind != .fuseOnly {
            await setState(FinalizeStateEvent(prefix: job.prefix, phase: .waiting))
        }
        startWorker()
    }

    /// 手動の確定し直し。生音声が残っていなければ、順番待ちへ入れずにerrorを返す
    func refinalize(prefix: String, speakers: Int?) async {
        do {
            _ = try readInfo(prefix: prefix)
        } catch {
            await dependencies.emit(.error("確定し直せません: \(error)"))
            return
        }
        await enqueue(FinalizeJob(prefix: prefix, speakers: speakers, manual: true))
    }

    /// serveの停止。待っている再試行と実行中の子processを止める。この間の失敗は数えない
    func shutdown() async {
        shuttingDown = true
        for timer in retryTimers.values {
            timer.cancel()
        }
        retryTimers = [:]
        queue.removeAll()
        worker?.cancel()
        fusionTask?.task.cancel()
        await worker?.value
    }

    // MARK: - 実行

    private func startWorker() {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while !shuttingDown, !queue.isEmpty {
            if let job = queue.startNext(isReady: { isReady($0) }) {
                if job.kind == .fuseOnly {
                    let task = Task { await self.processFusion(job) }
                    fusionTask = (job.prefix, task)
                    await task.value
                    fusionTask = nil
                    queue.finish(.completed)
                } else if await process(job), !shuttingDown {
                    // 一段目の確定の後に、二段目を別のjobとして積む（その間に他の収録の一段目を挟める）
                    queue.finish(.completed)
                    _ = queue.enqueue(FinalizeJob(prefix: job.prefix, kind: .fuseOnly))
                } else {
                    queue.finish(.failed)
                }
            } else {
                try? await dependencies.sleep(1)
            }
        }
        worker = nil
    }

    private func isReady(_ job: FinalizeJob) -> Bool {
        job.kind != .full
            || FinalizeGate.canStart(
                prefix: job.prefix, actual: dependencies.readActual(), nowMS: Self.ms(dependencies.now()))
    }

    /// 一段目の確定。取り込みまで成功したらtrue。
    /// 失敗の回数は認識の開始前に数える（子processごと落ちても、次の回復が数えた回数を見る）
    private func process(_ job: FinalizeJob) async -> Bool {
        await setState(FinalizeStateEvent(prefix: job.prefix, phase: .running))
        let sessionDirectory = CaptureSessionPaths.sessionDirectory(
            prefix: job.prefix, baseTemporaryDirectory: dependencies.rawBase)
        let attempt = FinalizeFailurePolicy.begin(sessionDirectory: sessionDirectory, kind: job.kind)
        await noteProblems(attempt.problems, prefix: job.prefix)
        do {
            let info = try readInfo(prefix: job.prefix)
            let outputDirectory = URL(fileURLWithPath: info.outputDirectory)
            let records = try await dependencies.archive.readRecords(prefix: job.prefix, in: outputDirectory)
            let resultURL = CaptureSessionPaths.finalizeResultURL(sessionDirectory: sessionDirectory)

            let run = try FirstStageCommit.run(
                importOnly: job.kind == .importOnly, prefix: job.prefix, records: records, device: info.device,
                resultURL: resultURL)
            if job.kind != .importOnly {
                let prefix = job.prefix
                // 行はAsyncStreamで1本の消費Taskへ順に渡し、runChildが戻る前に全行をnoteLineへ流し切る
                let (lines, continuation) = AsyncStream<String>.makeStream()
                let consumer = Task { [weak self] in
                    for await line in lines { await self?.noteLine(line, prefix: prefix) }
                }
                do {
                    try await dependencies.runChild(sessionDirectory, run, job.speakers) { line in
                        continuation.yield(line)
                    }
                } catch {
                    continuation.finish()
                    await consumer.value
                    throw error
                }
                continuation.finish()
                await consumer.value
            }
            let outcome = try await FirstStageCommit.commit(
                prefix: job.prefix, expectedRun: run, info: info, sessionDirectory: sessionDirectory,
                archive: dependencies.archive, receivedAt: Self.ms(dependencies.now()))
            await report(outcome, prefix: job.prefix)
            await dependencies.emit(.finalized(outcome.event))
            await reportRecovery(job.prefix)
            await setState(FinalizeStateEvent(prefix: job.prefix, phase: .finalized, run: run))
            return true
        } catch {
            await fail(job, attempt: attempt, error: error)
            return false
        }
    }

    // MARK: - 二段目（発話ごとの合成）

    /// `candidates.jsonl`の、合成の結果が無い行を合成し、L3の改訂を`timed.jsonl`へ足して`final.md`を書き直す。
    /// 済んだ行は読み直すだけなので、途中で落ちた後は続きから進む。仕事が残っていなければ何も伝えず終わる
    private func processFusion(_ job: FinalizeJob) async {
        let prefix = job.prefix
        do {
            let info = try readInfo(prefix: prefix)
            let dependencies = dependencies
            let report = try await StageTwoRunner.run(
                prefix: prefix, info: info, archive: dependencies.archive, fusion: dependencies.fusion,
                glossary: { dependencies.glossary().withSpeaker(info.owner) }, timeout: dependencies.fusionTimeout,
                started: { run in await self.beginFusionProgress(prefix: prefix, run: run) },
                progress: { [weak self] fraction in
                    Task { await self?.noteFusionProgress(fraction, prefix: prefix) }
                })
            // 仕事が残っていなければ何も伝えず終わる
            guard let report else { return }
            await dependencies.emit(.log("\(prefix): 合成が終わりました（\(report.revisionCount)件）"))
            await reportRecovery(prefix)
            await setState(FinalizeStateEvent(prefix: prefix, phase: .finalized, run: report.run))
        } catch where CancellationJudge.isCancellation(error) {
            // 確定し直しかserveの停止による取り消し。状態は取り消した側が決める（済んだ行は`candidates.jsonl`に残っている）
            return
        } catch {
            guard !shuttingDown else { return }
            await reportFailure(prefix, "\(prefix): 合成に失敗しました（確定済みの文のまま残します。次の起動で続きから合成します）: \(error)")
            await setState(
                FinalizeStateEvent(prefix: prefix, phase: .finalized, run: await latestFinalizedRun(prefix: prefix)))
        }
    }

    private func beginFusionProgress(prefix: String, run: Int?) async {
        await setState(FinalizeStateEvent(prefix: prefix, phase: .running, run: run, detail: "合成 0%"))
        lastFusionPercent[prefix] = 0
    }

    /// 合成の進捗は、前に伝えた割合から5ポイント進むごとに伝える
    private func noteFusionProgress(_ fraction: Double, prefix: String) async {
        let percent = Int((min(1, max(0, fraction)) * 100).rounded(.down))
        guard states[prefix]?.phase == .running, percent >= (lastFusionPercent[prefix] ?? 0) + 5 else { return }
        lastFusionPercent[prefix] = percent
        await setState(
            FinalizeStateEvent(prefix: prefix, phase: .running, run: states[prefix]?.run, detail: "合成 \(percent)%"))
    }

    private func report(_ outcome: SessionArchive.ImportOutcome, prefix: String) async {
        for match in outcome.plan.matches {
            await dependencies.emit(
                .log(
                    "\(prefix): 名前を引き継ぎました \(match.current) ← 前回の\(match.previous)（類似度 \(Self.format(match.similarity))）"
                ))
        }
        for closest in outcome.plan.closest {
            await dependencies.emit(
                .log(
                    "\(prefix): 名前を引き継げません \(closest.current)に最も近い前回の\(closest.previous)は類似度 \(Self.format(closest.similarity))（閾値 \(Self.format(SpeakerMatcher.threshold))）"
                ))
        }
    }

    private func noteLine(_ line: String, prefix: String) async {
        guard let progress = FinalizeProgress.parse(line) else {
            // `finalize:`で始まる行（完了や警告）だけをlogへ流す。FluidAudioのdebug logは、進捗が続いている確認にだけ使う
            if line.hasPrefix("finalize:") {
                await dependencies.emit(.log("\(prefix): \(line)"))
            }
            return
        }
        // 進捗は5%刻みで伝える
        guard progress.percent % 5 == 0, lastProgressPercent[prefix] != progress.percent,
            states[prefix]?.phase == .running
        else { return }
        lastProgressPercent[prefix] = progress.percent
        await setState(FinalizeStateEvent(prefix: prefix, phase: .running, detail: progress.detail))
    }

    // MARK: - 失敗

    /// 回数の読み書きの問題を伝える。読めない時は0回として数え続けるのでlogだけ、書けない時は次の回復の判断が狂うのでerror
    private func noteProblems(_ problems: [FinalizeFailurePolicy.Problem], prefix: String) async {
        for problem in problems {
            switch problem {
            case .countUnreadable(let reason):
                await dependencies.emit(.log("\(prefix): 失敗の回数を読めないため、0回として数えます: \(reason)"))
            case .countUnwritable(let reason):
                await reportFailure(prefix, "\(prefix): 失敗の回数を書けません: \(reason)")
            }
        }
    }

    private func fail(_ job: FinalizeJob, attempt: FinalizeFailurePolicy.Attempt, error: Error) async {
        guard !shuttingDown else {
            // serveの停止は失敗ではない。開始前に数えた回数を戻す
            FinalizeFailurePolicy.cancelled(attempt)
            return
        }
        let message = "\(error)"
        let failure = FinalizeFailurePolicy.failed(attempt, manual: job.manual)
        await noteProblems(failure.problems, prefix: job.prefix)
        switch failure.verdict {
        case .manual:
            await reportFailure(job.prefix, "\(job.prefix): 確定し直しに失敗しました: \(message)")
            await setState(
                FinalizeOutcomePolicy.afterManualFailure(
                    prefix: job.prefix, latestFinalizedRun: await latestFinalizedRun(prefix: job.prefix), error: message))
        case .gaveUp:
            await reportFailure(job.prefix, "\(job.prefix): 確定処理を諦めました（自動の再試行を使い切りました）: \(message)")
            await setState(FinalizeOutcomePolicy.gaveUp(prefix: job.prefix, error: message))
        case .retry(let delay):
            let retryAt = Self.ms(dependencies.now().addingTimeInterval(delay))
            await dependencies.emit(.log("\(job.prefix): 確定処理に失敗しました。\(Int(delay / 60))分後に再試行します: \(message)"))
            await setState(FinalizeOutcomePolicy.retrying(prefix: job.prefix, error: message, retryAt: retryAt))
            let prefix = job.prefix
            let sleep = dependencies.sleep
            retryTimers[prefix] = Task { [weak self] in
                // 待ちの取り消しは、手動の確定し直しかserveの停止による
                guard (try? await sleep(delay)) != nil else { return }
                await self?.retry(prefix: prefix)
            }
        }
    }

    private func retry(prefix: String) async {
        retryTimers[prefix] = nil
        await enqueue(FinalizeJob(prefix: prefix))
    }

    // MARK: - 起動時の回復

    /// 起動時に、確定していない収録を順番待ちへ入れる。`render`は`final.md`だけ書き直す
    func recover(actions: [RecoveryAction], gaveUp: [String]) async {
        for prefix in gaveUp {
            // 再起動で前のserveのエラーは消えるので、確定していないままの収録は報告し直す
            await reportFailure(prefix, "\(prefix): 確定処理を諦めました（自動の再試行を使い切りました）")
            await setState(FinalizeOutcomePolicy.gaveUp(prefix: prefix, error: "自動の再試行を使い切りました"))
        }
        for action in actions {
            switch action {
            case .finalize(let prefix):
                await enqueue(FinalizeJob(prefix: prefix))
            case .importResult(let prefix, _):
                await enqueue(FinalizeJob(prefix: prefix, kind: .importOnly))
            case .render(let prefix):
                await repair(prefix: prefix)
            case .fuse(let prefix):
                await enqueue(FinalizeJob(prefix: prefix, kind: .fuseOnly))
            }
        }
    }

    private func repair(prefix: String) async {
        do {
            let info = try readInfo(prefix: prefix)
            if let event = try await dependencies.archive.repair(
                prefix: prefix, in: URL(fileURLWithPath: info.outputDirectory), device: info.device)
            {
                await dependencies.emit(.finalized(event))
                await reportRecovery(prefix)
            }
        } catch {
            await reportFailure(prefix, "\(prefix): final.mdを書き直せません: \(error)")
        }
    }

    // MARK: - 補助

    /// `final.<prefix>`のkeyはここだけが覚える。ServeSessionの`failed to write final`も、確定の成功で消えるようここを通す
    func reportFailure(_ prefix: String, _ message: String) async {
        await dependencies.emit(errors.failed(.finalize(prefix: prefix), message: message))
    }

    func reportRecovery(_ prefix: String) async {
        if let event = errors.succeeded(.finalize(prefix: prefix)) {
            await dependencies.emit(event)
        }
    }

    private func readInfo(prefix: String) throws -> CaptureSessionInfo {
        let directory = CaptureSessionPaths.sessionDirectory(
            prefix: prefix, baseTemporaryDirectory: dependencies.rawBase)
        guard
            let info = try JSONFile.read(
                CaptureSessionInfo.self, from: CaptureSessionPaths.sessionInfoURL(sessionDirectory: directory))
        else {
            throw FinalizeQueueError.rawAudioMissing(prefix)
        }
        return info
    }

    private func latestFinalizedRun(prefix: String) async -> Int? {
        guard let info = try? readInfo(prefix: prefix),
            let records = try? await dependencies.archive.readRecords(
                prefix: prefix, in: URL(fileURLWithPath: info.outputDirectory))
        else { return nil }
        return FinalizedRuns.latestRun(in: records, device: info.device)
    }

    private func setState(_ state: FinalizeStateEvent) async {
        states[state.prefix] = state
        if state.phase != .running {
            lastProgressPercent[state.prefix] = nil
            lastFusionPercent[state.prefix] = nil
        }
        await dependencies.emit(.finalizeState(state))
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}
