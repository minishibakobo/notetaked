import NotetakeCore
import SwiftUI

/// ErrorBookの1件の赤い帯。何時から続いているかと、要約から省いた詳細を出す
struct ErrorEntryRow: View {
    let entry: ErrorEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(entry.summary)（\(StatusClockText.text(atMS: entry.sinceMS))から）")
                .fontWeight(.semibold)
                .foregroundStyle(Color.white)
            if let detail = entry.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Color(white: 0.85))
            }
        }
        .textSelection(.enabled)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red, in: RoundedRectangle(cornerRadius: 4))
    }
}
