import NotetakeCore
import SwiftUI

/// micまたはsystemの1行。グラフ・今の値・文字からの秒数・判定の文言
struct SourceLevelRow: View {
    let label: String
    let history: LevelHistory
    let message: IndicatorMessage
    /// 文字からの秒数の表示（収録中だけ）にしか使わないので、値でなく取り出す処理を受け、停止中は発話の一覧を走査させない
    let lastTextAtMS: () -> Int64?
    let idleNote: String?
    let isRecording: Bool
    let nowMS: Int64
    let windowMS: Int64

    private var valueText: String {
        guard let dbfs = history.latest(nowMS: nowMS)?.dbfs else { return "—" }
        return String(format: "%.0f dB", dbfs)
    }

    private var sinceText: String {
        "文字: \(StatusClockText.text(atMS: lastTextAtMS()))"
    }

    /// 判定の文言が空なら、停止中のモニターが使えない理由を出す
    private var noteText: String {
        if !message.text.isEmpty { return message.text }
        return idleNote ?? ""
    }

    private var noteColor: Color {
        message.text.isEmpty ? Color.secondary : message.severity.color
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(label)
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                LevelGraph(samples: history.samples, windowMS: windowMS, nowMS: nowMS, height: 28)
                Text(valueText)
                    .monospacedDigit()
                    .frame(width: 56, alignment: .trailing)
                if isRecording {
                    Text(sinceText)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 96, alignment: .leading)
                }
            }
            Text(noteText)
                .foregroundStyle(noteColor)
                .lineLimit(1)
                .frame(height: 16, alignment: .leading)
                .padding(.leading, 56)
        }
    }
}
