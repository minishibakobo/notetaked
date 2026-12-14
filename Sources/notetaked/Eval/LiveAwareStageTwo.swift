import Foundation

/// ライブ（L1 / L2）が確定した1発話。時刻は音声の先頭からのms
struct LiveUtterance: Equatable {
    var startMS: Int
    var endMS: Int
    var l1Text: String
    /// 合成（L2）の文。合成の結果が無い（失敗・待ち行列の見送り）発話はnil
    var l2Text: String?
}

/// 収録後の一括認識（L3）の1発話。時刻は音声の先頭からのms
struct BatchUtterance: Equatable {
    var startMS: Int
    var endMS: Int
    /// 合成なし（一段目）の文
    var stageOneText: String
    /// 二段目の合成をした文
    var stageTwoText: String
}

/// 層`batch-L3-live`の文。ライブの発話を、二段目の確定へどう反映するかの規則を持つ。
/// 照合は音声の先頭からのmsで行う。本番の二段目（`timed.jsonl`の壁時計の範囲で、同じdevice・sourceのライブの`seg`と重ねる）とは
/// 別の経路で、規則が同じ結果を出すかを実機のfixtureで確かめるための物差し。
/// 今は規則を入れておらず、`batch-L3`と同じ文を返す（規則は別のtaskで入れる）
enum LiveAwareStageTwo {
    static func text(batch: [BatchUtterance], live: [LiveUtterance]) -> String {
        batch.map(\.stageTwoText).joined()
    }
}
