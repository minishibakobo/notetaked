import Foundation
import NotetakeCore
import NotetakeEngine

/// iPhone appの収録後の確定（L3の二段）の順番待ちと、画面へ出す状態。
/// 一段目（話者付きの`final.md`）→ 二段目（端末上のLLMで合成して`final.md`を書き直す）を1件ずつ、収録の順に行う。
/// 実際の処理と回復の判断は`StandaloneFinalizer`（Engine）が持ち、ここは順番待ち・進み具合の表示・
/// 前面を離れた時の継続（`BGContinuedProcessingTask`、`ContinuedProcessingBridge`）・整形（`MobilePolisher`）への入口だけを持つ
@MainActor
@Observable
final class MobileFinalizer {
    /// 収録ごとの確定の状態（Macの`FinalizeStateEvent`と同じ型。`running`の`detail`が進み具合の文）
    private(set) var states: [String: FinalizeStateEvent] = [:]
    /// 収録ごとの全体の進み具合（0...1。一段目と二段目をまとめた割合）
    private(set) var progress: [String: Double] = [:]
    /// 収録ごとの、確定の後に残る知らせ（二段目の失敗・中断など。本文を含めない）
    private(set) var messages: [String: String] = [:]
    /// 収録の整形（`polished.md`）。画面が進み具合と失敗を読む
    let polisher: MobilePolisher
    /// 確定・整形・話者の名前付けで収録の読み物が変わるたびに増える。画面が読み直す合図
    private(set) var revision = 0

    private let engine: StandaloneFinalizer
    /// 確定し直しの依頼の印を書いている間（順番待ちへ入る前）の収録
    private var requesting: Set<String> = []
    /// 順番待ちの規則（重複排除・手動の優先・中断の先頭戻し・見送り）はMacと同じCoreの`FinalizeJobQueue`
    private var queue = FinalizeJobQueue()
    private let isRecordingOpen: @Sendable (String) async -> Bool
    private var worker: Task<Void, Never>?
    private var hadFailure = false
    private let continued = ContinuedProcessingBridge()

    /// - Parameters:
    ///   - fusion: 二段目と整形が共有する、app全体で1つの`FusionService`
    ///   - isRecordingOpen: 収録がまだ開いているか（マイクで収録中・Watchの小片が届き続ける）。
    ///     開いている収録は、仕事を始める時点で見送る
    init(fusion: FusionService, isRecordingOpen: @escaping @Sendable (String) async -> Bool) {
        let documents = MobileRecordingStore.documentsDirectory()
        polisher = MobilePolisher(fusion: fusion, documents: documents)
        self.isRecordingOpen = isRecordingOpen
        engine = StandaloneFinalizer(
            configuration: .init(
                captureRoot: MobileRecordingStore.captureRoot(), outputDirectory: documents,
                engines: { info, glossary, notice in
                    try await FinalizeEngines.device(
                        locale: Locale(identifier: "ja-JP"), glossary: glossary, mode: .dual, owner: info.owner,
                        log: { Diag.log("finalize: \($0)") }, notice: notice)
                },
                fusion: fusion,
                glossary: { owner in
                    GlossaryBuilder.load(
                        glossaryURL: GlossaryStore.defaultURL, owner: owner, outputDirectory: documents
                    ) { Diag.log("glossary: \($0)") }
                },
                isRecordingOpen: isRecordingOpen))
        continued.onExpired = { [weak self] in self?.continuedProcessingExpired() }
    }

    // MARK: - 状態

    func state(of prefix: String) -> FinalizeStateEvent? { states[prefix] }

    /// 順番待ちか実行中。確定し直し・整形・名前付けを出さない判断に使う
    func isBusy(_ prefix: String) -> Bool {
        queue.isBusy(prefix: prefix) || requesting.contains(prefix)
    }

    /// 順番待ちにいて、まだ始まっていない手動の確定し直し（取り消せる）
    func isQueuedRefinalize(_ prefix: String) -> Bool {
        queue.isQueuedManual(prefix: prefix)
    }

    /// 一覧と詳細に出す、確定の状態の文
    func statusText(prefix: String, entry: RecordingEntry) -> String {
        if let state = states[prefix] {
            switch state.phase {
            case .running, .waiting, .failed, .gaveUp:
                return FinalizeStatusLabel.text(for: state)
            case .finalized:
                break
            }
        }
        return entry.finalizedRun != nil ? "確定済み" : "未確定"
    }

    /// 人数を指定した確定し直しができるか。生音声が残っていて、確定が順番待ちでも実行中でもない
    func canRefinalize(_ entry: RecordingEntry) -> Bool {
        entry.hasRawAudio && !isBusy(entry.prefix)
    }

    // MARK: - 入口

    /// 収録の停止・区切りの後に呼ぶ。閉じる処理（`settled()`）を待ち終えた収録を、一段目から確定する
    func enqueue(prefix: String) {
        queue.discardDeferred(prefix: prefix)
        add(FinalizeJob(prefix: prefix))
    }

    /// 収録が閉じた（マイクの停止・区切り、Watchの収録の終わり）後に呼ぶ。開いていて見送った仕事のうち、
    /// もう開いていない収録のものを順番待ちへ積み直す（`enqueue`の仕事が見送られた場合の二重の守り）
    func retryDeferred() {
        let prefixes = queue.deferredPrefixes
        guard !prefixes.isEmpty else { return }
        Task { @MainActor [self] in
            var open: Set<String> = []
            for prefix in prefixes where await isRecordingOpen(prefix) { open.insert(prefix) }
            for job in queue.releaseDeferred(isOpen: { open.contains($0) }) { add(job) }
        }
    }

    /// 人数を指定した（nilなら指定しない）確定し直し。
    /// 手動の仕事は`FinalizeJobQueue`が、実行中の二段目を待たせずに積む規則を持つが、ここは`isBusy`で順番待ちか実行中の
    /// 収録を先に弾くので、実行中の二段目へ手動が重なることは無い（Macは重ねて、二段目を取り消す）。生音声が残っている収録でだけ行う。
    /// 順番待ちへ入れる前に依頼の印を置く（途中で落ちても、次の起動が続きから行い、7日の削除に当たらないように）
    func refinalize(prefix: String, speakers: Int?) {
        guard StandaloneFinalizer.hasRawAudio(prefix: prefix, captureRoot: MobileRecordingStore.captureRoot()) else {
            messages[prefix] = "生音声が残っていないため、確定し直せません"
            revision += 1
            return
        }
        guard !isBusy(prefix) else { return }
        requesting.insert(prefix)
        Task { @MainActor [self] in
            do {
                try await engine.requestRefinalize(prefix: prefix, speakers: speakers)
            } catch {
                // 印が置けなくても確定し直しは行う（落ちた時に続きから行えないだけ）
                Diag.log("finalize: \(prefix)の確定し直しの依頼を記録できません: \(error)")
            }
            requesting.remove(prefix)
            add(FinalizeJob(prefix: prefix, speakers: speakers, manual: true))
        }
    }

    /// まだ始まっていない確定し直しを取り消す。依頼の印も消す
    func cancelRefinalize(prefix: String) {
        guard isQueuedRefinalize(prefix) else { return }
        queue.removeQueuedManual(prefix: prefix)
        states[prefix] = nil
        Task { @MainActor [self] in
            await engine.cancelRefinalize(prefix: prefix)
            revision += 1
        }
    }

    /// 起動時の回復。7日を過ぎた生音声を消し、確定していない生音声（一段目）・取り込みの済んでいない結果・
    /// 二段目の途中の`candidates.jsonl`を、Macと同じ判断で順番待ちへ入れる
    /// - Parameter excluding: まだ小片が届き続けるかもしれないWatchの収録のprefix。確定の対象から外す
    ///   （途中までの生音声を確定して、後から届く小片を取りこぼさないため）
    func recoverAtLaunch(recordingPrefix: String? = nil, excluding: Set<String> = []) {
        Task { @MainActor [self] in
            let pruned = await engine.pruneRawAudio(recordingPrefix: recordingPrefix) { Diag.log("finalize: \($0)") }
            if !pruned.isEmpty { Diag.log("finalize: \(pruned.count)件の生音声を保持期間（\(RawAudioRetention.days)日）の経過で消しました") }
            var recovery = await engine.recovery(recordingPrefix: recordingPrefix)
            recovery.actions.removeAll { excluding.contains($0.prefix) }
            recovery.refinalizations.removeAll { excluding.contains($0.prefix) }
            recovery.gaveUp.removeAll { excluding.contains($0) }
            for error in recovery.errors { Diag.log("finalize: 生音声を読めません: \(error)") }
            for prefix in recovery.gaveUp {
                states[prefix] = FinalizeOutcomePolicy.gaveUp(
                    prefix: prefix, error: "自動の再試行を使い切りました（確定中にアプリが落ち続けたため、自動では続けません）")
            }
            // 確定し直しの途中で落ちた収録は、依頼の人数のまま続きから行う
            for request in recovery.refinalizations {
                add(FinalizeJob(prefix: request.prefix, speakers: request.speakers, manual: true))
            }
            for action in recovery.actions {
                switch action {
                case .finalize(let prefix): add(FinalizeJob(prefix: prefix))
                case .importResult(let prefix, _): add(FinalizeJob(prefix: prefix, kind: .importOnly))
                case .fuse(let prefix): add(FinalizeJob(prefix: prefix, kind: .fuseOnly))
                case .render(let prefix):
                    do {
                        try await engine.repair(prefix: prefix)
                        revision += 1
                    } catch {
                        Diag.log("finalize: \(prefix)のfinal.mdを書き直せません: \(error)")
                    }
                }
            }
            revision += 1
        }
    }

    /// 前面に戻った時。継続が打ち切られて止まっていた仕事を続きから再開する。
    /// 動いている仕事に継続の要求がまだ無ければ付ける（停止直後や起動時の回復は、前面になる前に始まりうるため）
    func didBecomeActive() {
        retryDeferred()
        if queue.isSuspended {
            queue.resume()
            startWorkerIfNeeded()
        } else if worker != nil {
            continued.begin(summary: "文字起こしの確定")
        }
    }

    private func add(_ job: FinalizeJob) {
        guard queue.enqueue(job) == .accepted else { return }
        messages[job.prefix] = nil
        if worker != nil { continued.begin(summary: "文字起こしの確定") }
        states[job.prefix] = FinalizeStateEvent(prefix: job.prefix, phase: .waiting)
        startWorkerIfNeeded()
    }

    // MARK: - 実行

    private func startWorkerIfNeeded() {
        guard worker == nil, !queue.isSuspended, !queue.isEmpty else { return }
        hadFailure = false
        continued.begin(summary: "文字起こしの確定")
        worker = Task { @MainActor [weak self] in await self?.drain() }
    }

    private func drain() async {
        while let job = queue.startNext() {
            let outcome = await process(job)
            queue.finish(outcome)
            if outcome == .failed { hadFailure = true }
            revision += 1
        }
        worker = nil
        continued.end(success: !hadFailure && !queue.isSuspended)
    }

    private func process(_ job: FinalizeJob) async -> FinalizeJobOutcome {
        let prefix = job.prefix
        var firstStageDone = job.kind == .fuseOnly
        states[prefix] = FinalizeStateEvent(prefix: prefix, phase: .running, detail: "準備中")
        progress[prefix] = FinalizeOverallProgress.start(of: job.kind)
        do {
            if job.kind != .fuseOnly {
                try await engine.finalize(
                    prefix: prefix, speakers: job.speakers, manual: job.manual, importOnly: job.kind == .importOnly
                ) { [weak self] update in
                    Task { @MainActor in self?.note(update, job: job) }
                }
                firstStageDone = true
                revision += 1
            }
            try await engine.fuse(prefix: prefix) { [weak self] update in
                Task { @MainActor in self?.note(update, job: job) }
            }
            progress[prefix] = 1
            states[prefix] = FinalizeOutcomePolicy.completed(prefix: prefix)
            continued.update(fraction: progress[prefix] ?? 0, subtitle: "完了")
            return .completed
        } catch let error as StandaloneFinalizerError where error == .recordingOpen(prefix) {
            Diag.log("finalize: \(prefix): 収録が開いているため見送ります（閉じた時に確定します）")
            states[prefix] = FinalizeOutcomePolicy.skipped().state
            progress[prefix] = nil
            return .skipped(job)
        } catch where CancellationJudge.isCancellation(error) {
            let display = FinalizeOutcomePolicy.interrupted(prefix: prefix)
            states[prefix] = display.state
            messages[prefix] = display.message
            return .interrupted(resume: job.afterInterruption(firstStageDone: firstStageDone))
        } catch {
            Diag.log("finalize: \(prefix): \(error)")
            let display = FinalizeOutcomePolicy.failed(prefix: prefix, firstStageDone: firstStageDone, error: "\(error)")
            states[prefix] = display.state
            messages[prefix] = display.message
            return .failed
        }
    }

    private func note(_ update: FinalizeUpdate, job: FinalizeJob) {
        // 終わった仕事の遅れた通知で、次の仕事の表示を上書きしない
        guard queue.running == job else { return }
        let overall = FinalizeOverallProgress.fraction(of: update, kind: job.kind)
        progress[job.prefix] = max(progress[job.prefix] ?? 0, overall)
        let label = FinalizeOverallProgress.label(of: update)
        states[job.prefix] = FinalizeStateEvent(prefix: job.prefix, phase: .running, detail: label)
        continued.update(fraction: progress[job.prefix] ?? overall, subtitle: label)
    }

    /// 継続が打ち切られた（時間切れ・資源不足）。進めている仕事を取り消して、前面に戻るまで新しい仕事を始めない。
    /// 取り消した仕事は順番待ちの先頭へ戻り、一段目なら最初から、一段目が済んでいれば二段目だけを`candidates.jsonl`の続きから行う
    private func continuedProcessingExpired() {
        queue.suspend()
        worker?.cancel()
    }

    // MARK: - 話者

    func speakersFile(prefix: String) async -> SpeakersFile? {
        try? await engine.speakers(prefix: prefix)
    }

    func rename(prefix: String, id: String, name: String) async throws {
        try await engine.renameSpeaker(prefix: prefix, id: id, name: name)
        revision += 1
    }

    /// 一段目が話者分離を行えなかった理由など
    func notices(prefix: String) async -> [String] {
        await engine.notices(prefix: prefix)
    }

    // MARK: - 整形

    /// `<prefix>.polished.md`を作る。確定が順番待ちか実行中の収録では行わない
    func polish(prefix: String) {
        guard !isBusy(prefix) else { return }
        polisher.polish(prefix: prefix) { [self] in revision += 1 }
    }
}
