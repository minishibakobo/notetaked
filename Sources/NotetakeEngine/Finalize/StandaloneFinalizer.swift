import Foundation
import NotetakeCore

/// 1台の端末の中で、収録後の確定（L3の二段）を行う。Macの`notetaked serve`（子processの`finalize`と`FinalizeQueue`）に当たるものを、
/// processを分けずに行う。順番待ちと前面を離れた時の継続は呼び出し側（iPhoneのapp）が持ち、ここは1件ずつの仕事と回復の判断だけを持つ。
///
/// 生音声は`<captureRoot>/<prefix>/`（`mic.pcm` / `mic.meta.jsonl` / `session.json`）、読み物と記録は`outputDirectory`に置く
public actor StandaloneFinalizer {
    public struct Configuration: Sendable {
        /// 一段目の認識の継ぎ目を作る。通知（`notice`）は、縮退したことなど利用者に伝える文（発話の本文を含めない）
        public typealias EnginesFactory =
            @Sendable (
                _ info: CaptureSessionInfo, _ glossary: Glossary, _ notice: @escaping @Sendable (String) -> Void
            ) async throws -> FinalizeEngines

        public var captureRoot: URL
        public var outputDirectory: URL
        public var engines: EnginesFactory
        /// 端末で1つの合成の入口。二段目のmodelと、ライブの合成との譲り合いを持つ。
        /// modelが無ければ（Apple Intelligenceが無効）modelを呼ばず、全行を`.kept(.unavailable)`にする
        public var fusion: FusionService
        /// 合成へ渡す用語集。`owner`は収録のownerの名前
        public var glossary: @Sendable (_ owner: String) -> Glossary
        public var fusionTimeout: Duration
        public var now: @Sendable () -> Date
        /// 収録がまだ開いているか。開いている収録の`timed.jsonl`へは、ライブの書き手が書き続けるので、確定は書かない。
        /// 起動時の回復の対象（scan）は仕事を始める前の時点のものなので、除外は仕事を始める時にここで判断する
        public var isRecordingOpen: @Sendable (_ prefix: String) async -> Bool

        public init(
            captureRoot: URL, outputDirectory: URL, engines: @escaping EnginesFactory,
            fusion: FusionService,
            glossary: @escaping @Sendable (_ owner: String) -> Glossary,
            fusionTimeout: Duration = .seconds(10), now: @escaping @Sendable () -> Date = { Date() },
            isRecordingOpen: @escaping @Sendable (_ prefix: String) async -> Bool = { _ in false }
        ) {
            self.captureRoot = captureRoot
            self.outputDirectory = outputDirectory
            self.engines = engines
            self.fusion = fusion
            self.glossary = glossary
            self.fusionTimeout = fusionTimeout
            self.now = now
            self.isRecordingOpen = isRecordingOpen
        }
    }

    public struct Refinalization: Sendable, Equatable {
        public var prefix: String
        public var speakers: Int?
    }

    /// 起動時の回復の判断
    public struct Recovery: Sendable, Equatable {
        public var actions: [RecoveryAction]
        /// 途中で落ちた手動の確定し直し（印が残っていて、生音声がある）。`actions`には出ない（確定済みのため）
        public var refinalizations: [Refinalization]
        /// 自動の再試行を使い切って、確定していない収録
        public var gaveUp: [String]
        /// 生音声ディレクトリを読めなかった理由
        public var errors: [String]
    }

    private let configuration: Configuration
    private let archive: SessionArchive

    public init(configuration: Configuration, archive: SessionArchive = SessionArchive()) {
        self.configuration = configuration
        self.archive = archive
    }

    // MARK: - 一段目

    /// 一段目の確定。2系統の一括認識と話者分離を行い、話者付きの`final.md`を書いて確定とする（合成はしない）。
    /// 生音声は消さない（消すのは`pruneRawAudio`）。候補は`<prefix>.candidates.jsonl`に残り、二段目が続ける。
    /// 失敗の回数（`finalize-attempts`）は**認識の開始前に+1**する。認識の最中にprocessごと落ちる（jetsam）と
    /// 例外を投げる機会が無いので、終わってからの加算では数えられず、同じ所で落ち続けるため。
    /// 成功で消し、取り消し（継続の打ち切り）と手動（`manual`）の失敗では開始前の値へ戻す
    /// - Parameter importOnly: `finalize.json`が既にあり、認識を行わず取り込みだけ行う（回復の`importResult`）。
    ///   認識しないので開始前の加算はせず、失敗した時だけ数える
    /// - Throws: 収録がまだ開いていれば`StandaloneFinalizerError.recordingOpen`（何も書かず、回数も数えない）
    public func finalize(
        prefix: String, speakers: Int?, manual: Bool = false, importOnly: Bool = false,
        progress: @escaping @Sendable (FinalizeUpdate) -> Void
    ) async throws {
        if await configuration.isRecordingOpen(prefix) { throw StandaloneFinalizerError.recordingOpen(prefix) }
        let captureDirectory = directory(prefix)
        let attempt = FinalizeFailurePolicy.begin(
            sessionDirectory: captureDirectory, kind: importOnly ? .importOnly : .full)
        do {
            try await runFirstStage(
                prefix: prefix, speakers: speakers, importOnly: importOnly, captureDirectory: captureDirectory,
                progress: progress)
            RefinalizeMarker.clear(captureDirectory: captureDirectory)
        } catch where CancellationJudge.isCancellation(error) {
            // 打ち切りは失敗でなく、確定し直しの依頼も残す（次に続きから行う）
            FinalizeFailurePolicy.cancelled(attempt)
            throw CancellationError()
        } catch {
            _ = FinalizeFailurePolicy.failed(attempt, manual: manual)
            // 手動の失敗は利用者に伝わる。自動では繰り返さず、利用者が改めて確定し直す
            if manual { RefinalizeMarker.clear(captureDirectory: captureDirectory) }
            throw error
        }
    }

    // MARK: - 確定し直しの依頼

    /// 手動の確定し直しの依頼の印（`RefinalizeMarker`）を置く。
    /// 利用者が頼んだ確定し直しなので、自動の再試行の回数は0へ戻す（`FinalizeFailurePolicy.manualRequested`。Macと同じ規則）
    public func requestRefinalize(prefix: String, speakers: Int?) throws {
        FinalizeFailurePolicy.manualRequested(sessionDirectory: directory(prefix))
        try RefinalizeMarker.write(speakers: speakers, captureDirectory: directory(prefix))
    }

    /// 利用者が確定し直しを取り消した。印を消す
    public func cancelRefinalize(prefix: String) {
        RefinalizeMarker.clear(captureDirectory: directory(prefix))
    }

    private func runFirstStage(
        prefix: String, speakers: Int?, importOnly: Bool, captureDirectory: URL,
        progress: @escaping @Sendable (FinalizeUpdate) -> Void
    ) async throws {
        let info = try readInfo(prefix: prefix)
        let output = configuration.outputDirectory
        let records = try await archive.readRecords(prefix: prefix, in: output)
        let resultURL = CaptureSessionPaths.finalizeResultURL(sessionDirectory: captureDirectory)
        let run = try FirstStageCommit.run(
            importOnly: importOnly, prefix: prefix, records: records, device: info.device, resultURL: resultURL)
        if !importOnly {
            let notices = NoticeCollector()
            progress(FinalizeUpdate(stage: .recognition, fraction: 0, detail: "認識の準備中"))
            defer { writeNotices(notices.all, captureDirectory: captureDirectory) }
            let engines = try await configuration.engines(info, configuration.glossary(info.owner)) { notices.add($0) }
            let meter = MeterBox(sources: Self.sources(in: captureDirectory))
            let result = try await FinalizeRunner.run(
                sessionDirectory: captureDirectory, run: run, speakers: speakers, engines: engines
            ) { source, stage, fraction in
                let total = meter.update(source: source, stage: stage, fraction: fraction)
                progress(
                    FinalizeUpdate(
                        stage: .recognition, fraction: total,
                        detail: "文字起こしと話者分離 \(Int((total * 100).rounded(.down)))%"))
            }
            // 候補を先に書く。先に`finalize.json`があると、取り込みの後に候補が無く、二段目が合成する行を持てない
            try CandidatesFile.write(
                result.candidates, to: SessionFiles.nextCandidatesURL(prefix: prefix, directory: output))
            try JSONFile.write(result.result, to: resultURL)
        }
        _ = try await FirstStageCommit.commit(
            prefix: prefix, expectedRun: run, info: info, sessionDirectory: captureDirectory, archive: archive,
            receivedAt: Self.ms(configuration.now()))
        progress(FinalizeUpdate(stage: .recognition, fraction: 1, detail: "文字起こしと話者分離 100%"))
    }

    // MARK: - 二段目

    /// 二段目の合成。`candidates.jsonl`の、結果が無い行（`.kept(.unavailable)`は、modelがあれば合成し直す）を直列に合成し、
    /// L3の改訂を`timed.jsonl`へ足して`final.md`を書き直す。済んだ行は読み直すだけなので、落ちた後は続きから進む。
    /// 仕事が残っていなければ何もせず0を返す。足した改訂の数を返す。
    /// 収録がまだ開いていれば`StandaloneFinalizerError.recordingOpen`を投げる
    @discardableResult
    public func fuse(prefix: String, progress: @escaping @Sendable (FinalizeUpdate) -> Void) async throws -> Int {
        if await configuration.isRecordingOpen(prefix) { throw StandaloneFinalizerError.recordingOpen(prefix) }
        let info = try readInfo(prefix: prefix)
        let configuration = configuration
        let report = try await StageTwoRunner.run(
            prefix: prefix, info: info, archive: archive, fusion: configuration.fusion,
            glossary: { configuration.glossary(info.owner) }, timeout: configuration.fusionTimeout,
            started: { _ in progress(FinalizeUpdate(stage: .fusion, fraction: 0, detail: "合成 0%")) },
            progress: { fraction in
                progress(
                    FinalizeUpdate(
                        stage: .fusion, fraction: fraction, detail: "合成 \(Int((fraction * 100).rounded(.down)))%"))
            })
        return report?.revisionCount ?? 0
    }

    // MARK: - 回復

    /// 起動時の回復。確定していない生音声（一段目）、取り込みの済んでいない結果、二段目の途中の`candidates.jsonl`を、
    /// Macと同じ`FinalizeRecovery`で判断する
    /// - Parameter recordingPrefix: 収録中のprefix。収録中の生音声は確定しない
    public func recovery(recordingPrefix: String?) async -> Recovery {
        let scan = FinalizeRecovery.scan(captureRoot: configuration.captureRoot, outputDirectory: configuration.outputDirectory)
        let actions = FinalizeRecovery.actions(
            facts: scan.facts, recordingPrefix: recordingPrefix, modelAvailable: await configuration.fusion.modelAvailable())
        var gaveUp = FinalizeRecovery.gaveUp(facts: scan.facts, recordingPrefix: recordingPrefix)
        var refinalizations: [Refinalization] = []
        for fact in scan.facts.sorted(by: { $0.prefix < $1.prefix }) where fact.prefix != recordingPrefix {
            let captureDirectory = directory(fact.prefix)
            guard let request = RefinalizeMarker.read(captureDirectory: captureDirectory) else { continue }
            let covered = actions.contains {
                switch $0 {
                case .finalize(let prefix), .importResult(let prefix, _): return prefix == fact.prefix
                case .render, .fuse: return false
                }
            }
            if covered { continue }
            if !Self.hasRawAudio(prefix: fact.prefix, captureRoot: configuration.captureRoot) {
                RefinalizeMarker.clear(captureDirectory: captureDirectory)
            } else if FinalizeRetryPolicy.isGivenUp(failureCount: fact.failureCount) {
                // 確定し直しの途中で落ち続けた。繰り返さないよう依頼を外し、外したことを伝える
                RefinalizeMarker.clear(captureDirectory: captureDirectory)
                gaveUp.append(fact.prefix)
            } else {
                refinalizations.append(Refinalization(prefix: fact.prefix, speakers: request.speakers))
            }
        }
        return Recovery(actions: actions, refinalizations: refinalizations, gaveUp: gaveUp, errors: scan.errors)
    }

    /// 取り込みの済んでいる収録の、`final.md`と`speakers.json`を`timed.jsonl`に合わせて書き直す（回復の`render`）
    public func repair(prefix: String) async throws {
        let info = try readInfo(prefix: prefix)
        _ = try await archive.repair(prefix: prefix, in: configuration.outputDirectory, device: info.device)
    }

    // MARK: - 生音声

    /// 一段目が済んで`RawAudioRetention.days`日を過ぎた生音声（`*.pcm`と`*.meta.jsonl`）を消す。消した収録のprefixを返す。
    /// 一段目が済んでいない（確定していない・取り込みの済んでいない結果がある）収録、確定し直しの依頼が残っている収録、
    /// 収録中の収録は消さない。
    /// `session.json`は残す（二段目が端末とownerを辿るため）。消せなければlogへ出して残す
    @discardableResult
    public func pruneRawAudio(
        recordingPrefix: String? = nil, log: @Sendable (String) -> Void = { _ in }
    ) -> [String] {
        let scan = FinalizeRecovery.scan(captureRoot: configuration.captureRoot, outputDirectory: configuration.outputDirectory)
        let plan = RawAudioPruner.plan(
            facts: scan.facts, recordingPrefix: recordingPrefix, now: configuration.now()
        ) { RawAudioPruner.inspect(captureDirectory: directory($0)) }
        var pruned: [String] = []
        for item in plan {
            var failed = false
            for url in item.files {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch CocoaError.fileNoSuchFile {
                    continue
                } catch {
                    failed = true
                    log("\(item.prefix): 生音声を消せません（\(url.lastPathComponent)）: \(error)")
                }
            }
            if !failed { pruned.append(item.prefix) }
        }
        return pruned
    }

    /// 生音声（`*.pcm`）が残っているか。人数を指定した確定し直しができるかの判断
    public static func hasRawAudio(prefix: String, captureRoot: URL) -> Bool {
        !rawPCMFiles(in: captureRoot.appendingPathComponent(prefix, isDirectory: true)).isEmpty
    }

    // MARK: - 話者

    public func speakers(prefix: String) throws -> SpeakersFile? {
        try SpeakersFile.read(from: SpeakersFile.url(prefix: prefix, directory: configuration.outputDirectory))
    }

    /// 話者に名前を付ける（空の名前は取り消し）。`timed.jsonl`・`speakers.json`・`final.md`を書き直す
    @discardableResult
    public func renameSpeaker(prefix: String, id: String, name: String) async throws -> FinalizedEvent {
        let info = try readInfo(prefix: prefix)
        return try await archive.renameSpeaker(
            prefix: prefix, in: configuration.outputDirectory, device: info.device, id: id, name: name)
    }

    /// 一段目が縮退した理由など、利用者に伝える文。無ければ空
    public func notices(prefix: String) -> [String] {
        let text = (try? String(contentsOf: noticesURL(directory(prefix)), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    // MARK: - 補助

    private func directory(_ prefix: String) -> URL {
        configuration.captureRoot.appendingPathComponent(prefix, isDirectory: true)
    }

    /// `session.json`。出力先は、書いた時の絶対pathでなく今の`outputDirectory`を使う（appのcontainerのpathが変わりうるため）
    private func readInfo(prefix: String) throws -> CaptureSessionInfo {
        guard
            var info = try JSONFile.read(
                CaptureSessionInfo.self, from: CaptureSessionPaths.sessionInfoURL(sessionDirectory: directory(prefix)))
        else { throw StandaloneFinalizerError.sessionInfoMissing(prefix) }
        info.outputDirectory = configuration.outputDirectory.path
        return info
    }

    private func noticesURL(_ captureDirectory: URL) -> URL {
        captureDirectory.appendingPathComponent("finalize-notice.txt")
    }

    private func writeNotices(_ notices: [String], captureDirectory: URL) {
        let url = noticesURL(captureDirectory)
        guard !notices.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? AtomicFile.write(Data((notices.joined(separator: "\n") + "\n").utf8), to: url)
    }

    private static func sources(in captureDirectory: URL) -> [Source] {
        [Source.mic, .system].filter {
            FileManager.default.fileExists(atPath: CaptureSessionPaths.pcmURL(sessionDirectory: captureDirectory, source: $0).path)
        }
    }

    private static func rawPCMFiles(in captureDirectory: URL) -> [URL] {
        [Source.mic, .system].map { CaptureSessionPaths.pcmURL(sessionDirectory: captureDirectory, source: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func ms(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

/// 一段目の通知（縮退の理由）を、並行に呼ばれるcallbackから集める
private final class NoticeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var notices: [String] = []

    func add(_ notice: String) {
        lock.withLock { if !notices.contains(notice) { notices.append(notice) } }
    }

    var all: [String] { lock.withLock { notices } }
}

private final class MeterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var meter: FinalizeProgressMeter

    init(sources: [Source]) {
        meter = FinalizeProgressMeter(sources: sources)
    }

    func update(source: Source, stage: FinalizeProgress.Stage, fraction: Double) -> Double {
        lock.withLock {
            meter.update(source: source, stage: stage, fraction: fraction)
            return meter.fraction
        }
    }
}
