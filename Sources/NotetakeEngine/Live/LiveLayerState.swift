import Foundation
import NotetakeCore

/// 3系統（速報S・確定S・D）の結果を、L0（暫定）・L1（Sの確定）・合成の入力（Sの確定とDの結果の組）へ振り分ける。
/// 時計は呼び出し側が渡す単調なms。actorにもSpeechにも依存しないので、固定の結果でそのまま試せる。
struct LiveLayerState: Sendable {
    /// `finish()`で待ちを残さず出し切るための「十分先の時刻」。足し算で溢れない大きさにする
    private static let endOfTimeMS = Int64.max / 4

    /// これ以下の音しか無い範囲の暫定文は出さない。無音（デジタル無音は-120）に認識が出す幻の文を、L0へ出さないため。
    /// 実収録の発話ごとのRMSは最小でも-65 dBFS台（これ以下は-120の無音の発話だけ）、雑音の-60 / -50 dBFSは暫定文が出ないので、その下に置く。根拠は`docs/eval/2026-12-14-quality-gaps.md`のQ3
    static let silenceFloorDBFS = -70.0

    /// 確定Sに覆われるまで暫定の文として並べる、速報Sの確定
    private struct QueuedFast {
        var piece: TranscriptPiece
        var arrivedMS: Int64

        var midpointMS: Int64 { (piece.startMS + piece.endMS) / 2 }
    }

    private var aligner: CandidateAligner
    /// 確定Sが付いている（`precise`）間は、速報Sの確定をL1にせず並びへ入れる。降格したら`false`
    private var precise: Bool
    /// Sが確定した範囲の終わり。Dの古い暫定でL0の表示が巻き戻らないようにする。確定Sが付く間は確定Sの確定の終わり
    private var finalizedEndMS = Int64.min
    /// 出した暫定文の終わり。確定で巻き戻す。その発話の暫定文は、後で静かになっても消さない（途中から小さくなる声を切らない）
    private var shownVolatileEndMS = Int64.min
    private var queuedFasts: [QueuedFast] = []
    /// 速報Sの今の暫定の文。並びの後ろへ続けて表示する
    private var fastVolatile = ""

    /// Dが無い`.single`は待っても組が増えないので、待たずに出す。
    /// 確定Sの確定は最大約11秒遅れてDの確定より後に来るので、Dの確定は30秒残す
    init(primaryWaitMS: Int64, precise: Bool = false) {
        aligner = CandidateAligner(primaryWaitMS: primaryWaitMS, orphanTTLMS: 30_000)
        self.precise = precise
    }

    /// 速報Sの暫定・確定
    mutating func fast(
        _ piece: TranscriptPiece, nowMS: Int64, levels: ChunkLevels
    ) -> [LiveLayerOutput] {
        let continuesShown = piece.startMS < shownVolatileEndMS
        // 空文の確定も発話の区切りなので、中身の有無に依らず出した記録を解く
        if piece.isFinal { shownVolatileEndMS = Int64.min }
        guard !piece.text.isEmpty else {
            fastVolatile = ""
            return due(nowMS: nowMS)
        }
        if !piece.isFinal {
            guard shouldShowVolatile(piece, levels: levels) else {
                fastVolatile = ""
                return due(nowMS: nowMS)
            }
            fastVolatile = piece.text
            return [.volatile(text: queuedText + fastVolatile)] + due(nowMS: nowMS)
        }
        let hadVolatile = !fastVolatile.isEmpty
        fastVolatile = ""
        guard precise else {
            finalizedEndMS = max(finalizedEndMS, piece.endMS)
            return promote(piece, nowMS: nowMS) + due(nowMS: nowMS)
        }
        let covered = (piece.startMS + piece.endMS) / 2 <= finalizedEndMS
        let silent = !continuesShown
            && (levels.maxDBFS(fromMS: piece.startMS, toMS: piece.endMS).map { $0 <= Self.silenceFloorDBFS } ?? false)
        if !covered && !silent {
            queuedFasts.append(QueuedFast(piece: piece, arrivedMS: nowMS))
        }
        let shown = queuedText
        return (shown.isEmpty && !hadVolatile ? [] : [.volatile(text: shown)]) + due(nowMS: nowMS)
    }

    /// 確定Sの確定。L1にし、その終わりまでに中点がある速報の確定は並びから外す。暫定は使わない
    mutating func precise(_ piece: TranscriptPiece, nowMS: Int64) -> [LiveLayerOutput] {
        guard precise, piece.isFinal else { return due(nowMS: nowMS) }
        finalizedEndMS = max(finalizedEndMS, piece.endMS)
        let before = queuedFasts.count
        queuedFasts.removeAll { $0.midpointMS <= finalizedEndMS }
        var outputs: [LiveLayerOutput] = []
        if !piece.text.isEmpty {
            let candidate = Self.candidate(from: piece, engine: .speech)
            let id = UUID()
            aligner.addPrimary(candidate, id: id, nowMS: nowMS)
            outputs.append(.primary(id: id, candidate: candidate, runs: piece.runs))
        }
        let shown = queuedText + fastVolatile
        if !shown.isEmpty || queuedFasts.count != before { outputs.append(.volatile(text: shown)) }
        return outputs + due(nowMS: nowMS)
    }

    /// 確定Sが使えなくなった。覆われていない速報の確定をL1として出し、以後は速報の確定をそのままL1にする
    mutating func preciseLost(nowMS: Int64) -> [LiveLayerOutput] {
        guard precise else { return due(nowMS: nowMS) }
        precise = false
        var outputs: [LiveLayerOutput] = []
        for queued in queuedFasts {
            finalizedEndMS = max(finalizedEndMS, queued.piece.endMS)
            outputs += promote(queued.piece, nowMS: nowMS)
        }
        queuedFasts = []
        // 新しいL1が出るとL0の表示は消えるので、今の暫定は出し直す
        if !fastVolatile.isEmpty { outputs.append(.volatile(text: fastVolatile)) }
        return outputs + due(nowMS: nowMS)
    }

    /// 確定Sに覆われていない速報の確定のうち、最も古いものが届いてからの経過。確定Sの黙り込みの判定に使う
    func oldestUncoveredFastAgeMS(nowMS: Int64) -> Int64? {
        queuedFasts.first.map { nowMS - $0.arrivedMS }
    }

    mutating func dictation(
        _ piece: TranscriptPiece, nowMS: Int64, levels: ChunkLevels
    ) -> [LiveLayerOutput] {
        guard !piece.text.isEmpty else { return due(nowMS: nowMS) }
        let candidate = Self.candidate(from: piece, engine: .dictation)
        if piece.isFinal {
            aligner.addSecondary(candidate, nowMS: nowMS)
            return due(nowMS: nowMS)
        }
        aligner.updateSecondaryVolatile(candidate)
        // 確定Sが付く間の表示は速報Sが約1秒で出すので、Dの暫定は同じ範囲の重複になる
        guard !precise, shouldShowVolatile(piece, levels: levels) else { return due(nowMS: nowMS) }
        return [.volatile(text: piece.text)] + due(nowMS: nowMS)
    }

    /// Dが使えなくなった。組が増えないので、待っていたprimaryも待たずに出す
    mutating func dictationLost(nowMS: Int64) -> [LiveLayerOutput] {
        aligner.setPrimaryWait(ms: 0)
        return due(nowMS: nowMS)
    }

    mutating func tick(nowMS: Int64) -> [LiveLayerOutput] {
        due(nowMS: nowMS)
    }

    /// 残りの待ちを全部出す。各primaryがちょうど1回`candidatesReady`になる
    mutating func drain() -> [LiveLayerOutput] {
        due(nowMS: Self.endOfTimeMS)
    }

    /// 履歴に音が無い範囲（履歴が無い・範囲が合わない）は止めない。音量を測れない時に文を落とす側へ倒さないため
    private mutating func shouldShowVolatile(_ piece: TranscriptPiece, levels: ChunkLevels) -> Bool {
        guard piece.endMS > finalizedEndMS else { return false }
        let continuesShown = piece.startMS < shownVolatileEndMS
        if !continuesShown,
            let peak = levels.maxDBFS(fromMS: max(piece.startMS, finalizedEndMS), toMS: piece.endMS),
            peak <= Self.silenceFloorDBFS
        {
            return false
        }
        shownVolatileEndMS = max(shownVolatileEndMS, piece.endMS)
        return true
    }

    private var queuedText: String {
        queuedFasts.map(\.piece.text).joined()
    }

    private mutating func promote(_ piece: TranscriptPiece, nowMS: Int64) -> [LiveLayerOutput] {
        let candidate = Self.candidate(from: piece, engine: .speech)
        let id = UUID()
        aligner.addPrimary(candidate, id: id, nowMS: nowMS)
        return [.primary(id: id, candidate: candidate, runs: piece.runs)]
    }

    private mutating func due(nowMS: Int64) -> [LiveLayerOutput] {
        aligner.due(nowMS: nowMS).map {
            .candidatesReady(id: $0.id, primary: $0.primary, secondaries: $0.secondaries)
        }
    }

    private static func candidate(from piece: TranscriptPiece, engine: FusionCandidate.Engine) -> FusionCandidate {
        FusionCandidate(
            engine: engine, text: piece.text, startMS: piece.startMS, endMS: piece.endMS,
            confidence: piece.confidence)
    }
}
