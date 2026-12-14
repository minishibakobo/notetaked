import Foundation

/// 表示の深刻度。cautionが黄、alertが赤、infoは色を付けない情報
public enum IndicatorSeverity: Sendable, Equatable {
    case normal, info, caution, alert
}
