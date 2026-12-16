import Foundation

enum BenchKind: String, Sendable {
    case final
    case volatile
    /// 待ちを打ち切った後の`finish()`で出た確定。遅れの値にならない（終了処理の時刻）ので、finalと分ける
    case forced
}

/// `score.rb`が読む認識器の記録の1行
struct BenchRow: Sendable, Equatable {
    var kind: BenchKind
    /// 流し始めからの到着ms
    var receivedMS: Int
    /// 結果の`audioTimeRange`（音声の先頭から）
    var startMS: Int
    var endMS: Int
    var text: String

    static let header = "kind\treceived_ms\tstart_ms\tend_ms\tspeaker\ttext"

    /// speakerは認識器が持たないので空
    var line: String {
        "\(kind.rawValue)\t\(receivedMS)\t\(startMS)\t\(endMS)\t\t\(Self.flatten(text))"
    }

    /// `--fast-feed`の記録は、到着が実時間でない印を先頭に置く。`score.rb`はこれがあると遅れを出さない
    static let fastFeedMark = "# feed=fast"

    static func fileText(_ rows: [BenchRow], fastFeed: Bool = false) -> String {
        ((fastFeed ? [fastFeedMark] : []) + [header] + rows.map(\.line)).joined(separator: "\n") + "\n"
    }

    /// `\r\n`は1文字に束ねられるので、scalarごとに置き換えて区切りを残さない
    private static func flatten(_ text: String) -> String {
        String(
            String.UnicodeScalarView(
                text.unicodeScalars.map { $0 == "\t" || $0 == "\n" || $0 == "\r" ? " " : $0 }))
    }
}
