import Foundation

public enum SessionArchiveError: Error, Equatable {
    /// 収録中の収録は、確定処理の取り込みも改名もまとめるもできない
    case recording(String)
    case missingTimed(String)
    /// `speakers.json`が無い、または従来の形式で、確定済みの収録ではない
    case notFinalized(String)
    case unknownSpeaker(String)
}

/// 出力ディレクトリへの書き込みの唯一の入口。`final.md`を作る関数もここに1つだけある。
/// 収録中の1つの収録は`SessionStore`の開いたhandleへ書き、それ以外の収録への書き込みは、
/// 待ち合わせを挟まない同期の処理で行う。このため確定処理の取り込み、改名、まとめるは、
/// 他の書き込みと入れ違わずに最後まで進む
public actor SessionArchive {
    public struct ImportOutcome: Sendable {
        public var plan: FinalizeImportPlan
        public var event: FinalizedEvent
        /// 同じ回の`finalized`が既にあり、追記を飛ばした
        public var skipped: Bool
    }

    private let timeZone: TimeZone
    private var current: (store: SessionStore, directory: URL)?

    public init(timeZone: TimeZone = .current) {
        self.timeZone = timeZone
    }

    public var currentPrefix: String? { current?.store.prefix }

    // MARK: - 収録中の収録

    /// 収録を始める。以後`appendLive`はこの収録へ書く。`livePlatform`は`live.txt`へ本文を足す発話のplatform
    public func begin(prefix: String, in directory: URL, livePlatform: Platform = .mac) {
        current = (SessionStore(directory: directory, prefix: prefix, livePlatform: livePlatform), directory)
    }

    /// 収録中の収録の`timed.jsonl`へ足す。収録の端末の発話の本文は`live.txt`にも足す
    public func appendLive(_ record: Record) async throws {
        guard let current else { throw SessionArchiveError.recording("収録していません") }
        try await current.store.append(record)
    }

    /// 収録を閉じる。`session_end`を足し、ここまでの発話で`final.md`を書く。収録していなければ何もしない
    public func endCurrent(endedMS: Int64) async throws {
        guard let current else { return }
        self.current = nil
        do {
            try await current.store.append(.sessionEnd(SessionEndRecord(ended: endedMS)))
        } catch {
            await current.store.close()
            throw error
        }
        await current.store.close()
        try renderFinal(prefix: current.store.prefix, in: current.directory)
    }

    /// 開始に失敗した収録を、`session_end`も`final.md`も書かずに閉じる
    public func abandonCurrent() async {
        guard let current else { return }
        self.current = nil
        await current.store.close()
    }

    // MARK: - 収録ごとの書き込み

    public func readRecords(prefix: String, in directory: URL) throws -> [Record] {
        let url = SessionFiles.timedURL(prefix: prefix, directory: directory)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SessionArchiveError.missingTimed(prefix)
        }
        // 電源断などで壊れたbyteがあっても、読める行を使う
        return SessionTranscript.records(timedText: String(decoding: try Data(contentsOf: url), as: UTF8.self))
    }

    /// `timed.jsonl`から`final.md`を作り直す。`final.md`を作る唯一の関数
    public func renderFinal(prefix: String, in directory: URL) throws {
        let url = SessionFiles.timedURL(prefix: prefix, directory: directory)
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        try AtomicFile.write(
            Data(SessionTranscript.markdown(timedText: text, timeZone: timeZone).utf8),
            to: SessionFiles.finalURL(prefix: prefix, directory: directory))
    }

    // MARK: - 確定処理

    /// 確定処理の結果を取り込む。何度行っても同じ結果になる。
    /// `speakers.json`、`timed.jsonl`への追記（1回の書き込み）、`final.md`の順に書く。
    /// 同じ回の`finalized`が`timed.jsonl`に既にあれば追記を飛ばし、残りだけをやり直す
    public func importFinalize(
        result: FinalizeResult, info: CaptureSessionInfo, prefix: String, receivedAt: Int64
    ) throws -> ImportOutcome {
        guard prefix != currentPrefix else { throw SessionArchiveError.recording(prefix) }
        let directory = URL(fileURLWithPath: info.outputDirectory)
        let records = try readRecords(prefix: prefix, in: directory)
        let speakersURL = SpeakersFile.url(prefix: prefix, directory: directory)
        let plan = FinalizeImport.plan(
            result: result, info: info, prefix: prefix, previous: try SpeakersFile.read(from: speakersURL),
            receivedAt: receivedAt)
        let skipped = FinalizeImport.isImported(run: result.run, in: records)
        let speakers = plan.speakers.reconciled(with: skipped ? records : records + plan.records)
        try speakers.write(to: speakersURL)
        if !skipped {
            try TimedFile.append(plan.records, to: SessionFiles.timedURL(prefix: prefix, directory: directory))
        }
        try renderFinal(prefix: prefix, in: directory)
        return ImportOutcome(
            plan: plan,
            event: FinalizedEvent(prefix: prefix, run: result.run, speakers: speakers.speakers.map(SpeakerSummary.init)),
            skipped: skipped)
    }

    /// 二段目の合成の結果（L3の改訂）を`timed.jsonl`へ1回の書き込みで足し、`final.md`を書き直す。
    /// 既にL3の改訂がある発話（`unavailable`の改訂は除く。合成し直した結果が後勝ちで置き換える）の分は足さないので、落ちた後にやり直しても二重に書かない。
    /// 足す改訂が無くても`final.md`は書き直す
    public func applyRevisions(_ revisions: [RevisionRecord], prefix: String, in directory: URL) throws {
        guard prefix != currentPrefix else { throw SessionArchiveError.recording(prefix) }
        var revised = StageTwoPlan.settledIDs(records: try readRecords(prefix: prefix, in: directory))
        var fresh: [Record] = []
        for revision in revisions where revised.insert(revision.segment).inserted {
            fresh.append(.revision(revision))
        }
        if !fresh.isEmpty {
            try TimedFile.append(fresh, to: SessionFiles.timedURL(prefix: prefix, directory: directory))
        }
        try renderFinal(prefix: prefix, in: directory)
    }

    /// 確定済みの収録の話者に名前を付ける。名前は`timed.jsonl`の`speaker_name`に回の番号を付けて残し、
    /// `speakers.json`と`final.md`を書き直す。空の名前は取り消し
    public func renameSpeaker(
        prefix: String, in directory: URL, device: String, id: String, name: String
    ) throws -> FinalizedEvent {
        try edit(prefix: prefix, in: directory, device: device) { run, file in
            guard let renamed = file.renaming(id: id, to: name) else { throw SessionArchiveError.unknownSpeaker(id) }
            return ([.speakerName(SpeakerNameRecord(speaker: id, name: name, run: run))], renamed)
        }
    }

    /// 確定済みの収録の話者`from`を`into`へまとめる。記録だけで直すので、生音声が無くてもできる
    public func mergeSpeakers(
        prefix: String, in directory: URL, device: String, from: String, into: String
    ) throws -> FinalizedEvent {
        try edit(prefix: prefix, in: directory, device: device) { run, file in
            guard file.speakers.contains(where: { $0.id == from }) else { throw SessionArchiveError.unknownSpeaker(from) }
            guard file.speakers.contains(where: { $0.id == into }), from != into else {
                throw SessionArchiveError.unknownSpeaker(into)
            }
            guard let merged = file.merging(from: from, into: into) else { throw SessionArchiveError.unknownSpeaker(from) }
            return ([.speakerMerge(SpeakerMergeRecord(run: run, from: from, into: into))], merged)
        }
    }

    /// 取り込みの後に途中で終わった収録の`speakers.json`と`final.md`を、`timed.jsonl`に合わせて直す
    public func repair(prefix: String, in directory: URL, device: String) throws -> FinalizedEvent? {
        guard prefix != currentPrefix else { throw SessionArchiveError.recording(prefix) }
        let records = try readRecords(prefix: prefix, in: directory)
        guard let run = FinalizedRuns.latestRun(in: records, device: device) else { return nil }
        let speakersURL = SpeakersFile.url(prefix: prefix, directory: directory)
        var summaries: [SpeakerSummary] = []
        if let file = try SpeakersFile.read(from: speakersURL), file.run == run {
            let repaired = file.reconciled(with: records)
            try repaired.write(to: speakersURL)
            summaries = repaired.speakers.map(SpeakerSummary.init)
        }
        try renderFinal(prefix: prefix, in: directory)
        return FinalizedEvent(prefix: prefix, run: run, speakers: summaries)
    }

    private func edit(
        prefix: String, in directory: URL, device: String,
        change: (_ run: Int, _ file: SpeakersFile) throws -> (records: [Record], file: SpeakersFile)
    ) throws -> FinalizedEvent {
        guard prefix != currentPrefix else { throw SessionArchiveError.recording(prefix) }
        let records = try readRecords(prefix: prefix, in: directory)
        let speakersURL = SpeakersFile.url(prefix: prefix, directory: directory)
        guard let run = FinalizedRuns.latestRun(in: records, device: device),
            let file = try SpeakersFile.read(from: speakersURL), file.run == run
        else {
            throw SessionArchiveError.notFinalized(prefix)
        }
        let edited = try change(run, file)
        try TimedFile.append(edited.records, to: SessionFiles.timedURL(prefix: prefix, directory: directory))
        try edited.file.write(to: speakersURL)
        try renderFinal(prefix: prefix, in: directory)
        return FinalizedEvent(prefix: prefix, run: run, speakers: edited.file.speakers.map(SpeakerSummary.init))
    }
}
