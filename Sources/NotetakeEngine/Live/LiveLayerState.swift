import Foundation
import NotetakeCore

/// 2系統の結果を、L0（暫定）・L1（Sの確定）・合成の入力（Sの確定とDの結果の組）へ振り分ける。
/// 時計は呼び出し側が渡す単調なms。actorにもSpeechにも依存しないので、固定の結果でそのまま試せる。
struct LiveLayerState: Sendable {
    /// `finish()`で待ちを残さず出し切るための「十分先の時刻」。足し算で溢れない大きさにする
    private static let endOfTimeMS = Int64.max / 4

    /// これ以下の音しか無い範囲の暫定文は出さない。無音（デジタル無音は-120）に認識が出す幻の文を、L0へ出さないため。
    /// 実収録の発話ごとのRMSは最小でも-65 dBFS台（これ以下は-120の無音の発話だけ）、雑音の-60 / -50 dBFSは暫定文が出ないので、その下に置く。根拠は`docs/eval/2026-12-14-quality-gaps.md`のQ3
    static let silenceFloorDBFS = -70.0

    private var aligner: CandidateAligner
    /// Sが確定した範囲の終わり。Dの古い暫定でL0の表示が巻き戻らないようにする
    private var finalizedEndMS = Int64.min
    /// 出した暫定文の終わり。確定で巻き戻す。その発話の暫定文は、後で静かになっても消さない（途中から小さくなる声を切らない）
    private var shownVolatileEndMS = Int64.min

    /// Dが無い`.single`は待っても組が増えないので、待たずに出す
    init(primaryWaitMS: Int64) {
        aligner = CandidateAligner(primaryWaitMS: primaryWaitMS)
    }

    mutating func speech(
        _ piece: TranscriptPiece, nowMS: Int64, levels: ChunkLevels
    ) -> [LiveLayerOutput] {
        // 空文の確定も発話の区切りなので、中身の有無に依らず出した記録を解く
        if piece.isFinal { shownVolatileEndMS = Int64.min }
        guard !piece.text.isEmpty else { return due(nowMS: nowMS) }
        if !piece.isFinal {
            return volatile(piece, levels: levels) + due(nowMS: nowMS)
        }
        finalizedEndMS = max(finalizedEndMS, piece.endMS)
        let candidate = Self.candidate(from: piece, engine: .speech)
        let id = UUID()
        aligner.addPrimary(candidate, id: id, nowMS: nowMS)
        return [.primary(id: id, candidate: candidate, runs: piece.runs)] + due(nowMS: nowMS)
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
        return volatile(piece, levels: levels) + due(nowMS: nowMS)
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
    private mutating func volatile(_ piece: TranscriptPiece, levels: ChunkLevels) -> [LiveLayerOutput] {
        guard piece.endMS > finalizedEndMS else { return [] }
        let continuesShown = piece.startMS < shownVolatileEndMS
        if !continuesShown,
            let peak = levels.maxDBFS(fromMS: max(piece.startMS, finalizedEndMS), toMS: piece.endMS),
            peak <= Self.silenceFloorDBFS
        {
            return []
        }
        shownVolatileEndMS = max(shownVolatileEndMS, piece.endMS)
        return [.volatile(text: piece.text)]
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
