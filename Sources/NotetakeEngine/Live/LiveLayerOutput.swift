import Foundation
import NotetakeCore

/// 多層の文字起こしのうち、ライブで出る層。
/// L0は`volatile`（暫定）、L1は`primary`（Sの確定）。`candidatesReady`は合成（L2）の入力で、
/// 各`primary`についてちょうど1回出る。
public enum LiveLayerOutput: Sendable {
    case volatile(text: String)
    /// `runs`は確定の文のrun単位の時間範囲（`TranscriptPiece.runs`）。収録後の二段目が、ライブの文を確定版の境界で切り分けるために使う
    case primary(id: UUID, candidate: FusionCandidate, runs: [TranscriptRun])
    case candidatesReady(id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate])
    case log(String)
    case error(String)
}
