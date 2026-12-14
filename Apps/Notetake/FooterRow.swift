import SwiftUI

/// 最下行。収録の状態文字列と蓋の状態
struct FooterRow: View {
    let statusText: String
    let clamshellClosed: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(statusText)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if clamshellClosed {
                Text("蓋: 閉")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
