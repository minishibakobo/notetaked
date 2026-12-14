import NotetakeCore
import SwiftUI

/// daemonの更新が止まった時の赤い帯
struct DaemonBannerRow: View {
    let message: IndicatorMessage

    var body: some View {
        Text(message.text)
            .fontWeight(.semibold)
            .foregroundStyle(Color.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red, in: RoundedRectangle(cornerRadius: 4))
    }
}
