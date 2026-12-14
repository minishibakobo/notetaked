import Foundation

/// serveの帯。daemonの失敗が同時にあれば、別の帯にせず2行目の理由として持つ
public struct ServeBanner: Equatable, Sendable {
    public var text: String
    public var reason: String?

    public init(text: String, reason: String?) {
        self.text = text
        self.reason = reason
    }
}
