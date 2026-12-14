import Foundation
import NotetakeCore

/// 2系統の結果を、L0（暫定）・L1（Sの確定）・合成の入力（Sの確定とDの結果の組）へ振り分ける。
/// 時計は呼び出し側が渡す単調なms。actorにもSpeechにも依存しないので、固定の結果でそのまま試せる。
struct LiveLayerState: Sendable {
    /// `finish()`で待ちを残さず出し切るための「十分先の時刻」。足し算で溢れない大きさにする
    private static let endOfTimeMS = Int64.max / 4

    private var aligner: CandidateAligner
    /// Sが確定した範囲の終わり。Dの古い暫定でL0の表示が巻き戻らないようにする
    private var finalizedEndMS = Int64.min

    /// Dが無い`.single`は待っても組が増えないので、待たずに出す
    init(primaryWaitMS: Int64) {
        aligner = CandidateAligner(primaryWaitMS: primaryWaitMS)
    }

    mutating func speech(_ piece: TranscriptPiece, nowMS: Int64) -> [LiveLayerOutput] {
        guard !piece.text.isEmpty else { return due(nowMS: nowMS) }
        if !piece.isFinal {
            return volatile(piece) + due(nowMS: nowMS)
        }
        finalizedEndMS = max(finalizedEndMS, piece.endMS)
        let candidate = Self.candidate(from: piece, engine: .speech)
        let id = UUID()
        aligner.addPrimary(candidate, id: id, nowMS: nowMS)
        return [.primary(id: id, candidate: candidate, runs: piece.runs)] + due(nowMS: nowMS)
    }

    mutating func dictation(_ piece: TranscriptPiece, nowMS: Int64) -> [LiveLayerOutput] {
        guard !piece.text.isEmpty else { return due(nowMS: nowMS) }
        let candidate = Self.candidate(from: piece, engine: .dictation)
        if piece.isFinal {
            aligner.addSecondary(candidate, nowMS: nowMS)
            return due(nowMS: nowMS)
        }
        aligner.updateSecondaryVolatile(candidate)
        return volatile(piece) + due(nowMS: nowMS)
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

    private func volatile(_ piece: TranscriptPiece) -> [LiveLayerOutput] {
        piece.endMS > finalizedEndMS ? [.volatile(text: piece.text)] : []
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
