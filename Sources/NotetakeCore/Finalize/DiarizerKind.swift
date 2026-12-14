import Foundation

/// 話者分離の方式
public enum DiarizerKind: String, Codable, Sendable, CaseIterable {
    /// pyannote系（segmentation + embedding + クラスタリング）。音声の全体を見て声の特徴で集める
    case offline
    /// Sortformer（end-to-end。同時に4人まで）
    case sortformer
    /// LS-EEND（end-to-end）
    case lseend
}
