import SwiftUI

/// 停止中のsystem行。グラフは出さない
struct SystemStoppedRow: View {
    var body: some View {
        HStack(spacing: 8) {
            Text("system")
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            Text("停止中（収録中のみ表示します）")
                .foregroundStyle(.secondary)
        }
    }
}
