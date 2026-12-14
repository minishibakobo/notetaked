import Foundation

/// 確定が「この収録はまだ開いているか」を問い合わせる口。確定の部品（`MobileFinalizer`）は`MobileModel`より先に作るので、
/// 問い合わせ先は後から結ぶ。結ぶまでは「開いていない」と答える
final class RecordingOpenProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var query: (@Sendable (String) async -> Bool)?

    func bind(_ query: @escaping @Sendable (String) async -> Bool) {
        lock.withLock { self.query = query }
    }

    func isOpen(_ prefix: String) async -> Bool {
        let query = lock.withLock { self.query }
        return await query?(prefix) ?? false
    }
}
