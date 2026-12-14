import Foundation

/// 端末ごとに1本の合成の待ち行列。溢れたら優先度でなく到着順で最古を諦める
/// （優先度で諦めるとwatchが永久に残り、古いL1の確定が止まるため）。
public struct FusionQueuePolicy: Sendable {
    public enum Priority: Sendable {
        case mic
        case watch
    }

    private struct Entry {
        var id: UUID
        var priority: Priority
    }

    private let capacity: Int
    private var entries: [Entry] = []

    public init(capacity: Int = 3) {
        self.capacity = capacity
    }

    /// 返すのは容量を超えて諦めたid（L1のまま確定する）。
    public mutating func enqueue(_ id: UUID, priority: Priority) -> [UUID] {
        entries.append(Entry(id: id, priority: priority))
        var dropped: [UUID] = []
        while entries.count > capacity {
            dropped.append(entries.removeFirst().id)
        }
        return dropped
    }

    /// 待ち行列から取り下げる。返すのは実際に待っていて外したid（modelへ渡った後のものは含まれない）
    public mutating func withdraw(_ ids: Set<UUID>) -> [UUID] {
        let withdrawn = entries.filter { ids.contains($0.id) }.map(\.id)
        entries.removeAll { ids.contains($0.id) }
        return withdrawn
    }

    public mutating func next() -> UUID? {
        let index = entries.firstIndex { $0.priority == .mic } ?? entries.indices.first
        guard let index else { return nil }
        return entries.remove(at: index).id
    }
}
