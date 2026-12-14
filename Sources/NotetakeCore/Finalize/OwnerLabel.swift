import Foundation

public enum OwnerLabel {
    /// systemの発話に付く既定のラベル
    public static let remote = "リモート"

    public static func label(for source: Source, configuredOwner: String) -> String {
        source == .system ? remote : configuredOwner
    }
}
