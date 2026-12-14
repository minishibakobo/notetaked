import NotetakeCore
import SwiftUI

/// serveが動いていない時の赤い帯。daemonの失敗の要約は同じ帯の2行目に畳む
struct ServeBannerRow: View {
    let banner: ServeBanner

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(banner.text)
                .fontWeight(.semibold)
                .foregroundStyle(Color.white)
            if let reason = banner.reason {
                Text(reason)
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
