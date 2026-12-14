import Foundation

/// Sの確定（primary）にDの結果（secondary）を時刻で組にする。
/// 時計は呼び出し側が渡す単調なms。壁時計に依存しないのでテストで進められる。
public struct CandidateAligner: Sendable {
    public typealias Due = (id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate])

    private struct Pending {
        var id: UUID
        var primary: FusionCandidate
        var arrivedMS: Int64
        var secondaries: [FusionCandidate] = []
    }

    private struct Arrived {
        var candidate: FusionCandidate
        var arrivedMS: Int64
    }

    private var primaryWaitMS: Int64
    private let secondaryMustBeMostlyInside: Bool
    private let orphanTTLMS: Int64
    private var pending: [Pending] = []
    // primaryが出た後・来る前のDの確定も、重なるL1が来れば使うため、TTLの間は割り当て済みでも残す。
    private var finals: [Arrived] = []
    private var volatile: FusionCandidate?

    /// - Parameter secondaryMustBeMostlyInside: trueなら、Dの長さの8割以上が収まるSにだけ組にする。
    ///   収録後の一括認識は、Dが無音で区切られず全体で1句になり、Sが複数の句に分かれるので、
    ///   既定の規則（短い方の半分以上）だとDの全文が全ての句に付く。ライブは両方が小片ごとに確定するので既定のまま
    public init(primaryWaitMS: Int64 = 4_000, orphanTTLMS: Int64 = 10_000, secondaryMustBeMostlyInside: Bool = false) {
        self.primaryWaitMS = primaryWaitMS
        self.orphanTTLMS = orphanTTLMS
        self.secondaryMustBeMostlyInside = secondaryMustBeMostlyInside
    }

    private func pairs(_ primary: FusionCandidate, _ secondary: FusionCandidate) -> Bool {
        secondaryMustBeMostlyInside ? primary.containsAlmostAllOf(secondary) : secondary.belongs(with: primary)
    }

    /// Dが使えなくなった時に、組が増えないprimaryをこれ以上待たせない。待っているものは次の`due`で出る。
    public mutating func setPrimaryWait(ms: Int64) {
        primaryWaitMS = ms
    }

    /// 同じidを2回渡さない前提（渡すと同じprimaryが2回dueに出る）。
    public mutating func addPrimary(_ c: FusionCandidate, id: UUID, nowMS: Int64) {
        dropExpiredFinals(nowMS: nowMS)
        var entry = Pending(id: id, primary: c, arrivedMS: nowMS)
        entry.secondaries = finals.map(\.candidate).filter { pairs(c, $0) }
        pending.append(entry)
    }

    public mutating func addSecondary(_ c: FusionCandidate, nowMS: Int64) {
        dropExpiredFinals(nowMS: nowMS)
        finals.append(Arrived(candidate: c, arrivedMS: nowMS))
        for index in pending.indices where pairs(pending[index].primary, c) {
            pending[index].secondaries.append(c)
        }
        if let current = volatile, current.overlaps(c) {
            volatile = nil
        }
    }

    public mutating func updateSecondaryVolatile(_ c: FusionCandidate) {
        volatile = c
    }

    public mutating func due(nowMS: Int64) -> [Due] {
        dropExpiredFinals(nowMS: nowMS)
        var ready: [Due] = []
        var waiting: [Pending] = []
        for entry in pending {
            if !entry.secondaries.isEmpty {
                ready.append((entry.id, entry.primary, entry.secondaries.sorted { $0.startMS < $1.startMS }))
            } else if nowMS - entry.arrivedMS >= primaryWaitMS {
                let fallback = volatile.flatMap { $0.belongs(with: entry.primary) ? [$0] : nil } ?? []
                ready.append((entry.id, entry.primary, fallback))
            } else {
                waiting.append(entry)
            }
        }
        pending = waiting
        return ready
    }

    private mutating func dropExpiredFinals(nowMS: Int64) {
        finals.removeAll { nowMS - $0.arrivedMS >= orphanTTLMS }
    }
}
