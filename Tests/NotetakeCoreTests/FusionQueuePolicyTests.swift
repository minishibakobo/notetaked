import Foundation
import Testing
@testable import NotetakeCore

@Test func queueDropsOldestWhenCapacityExceeded() {
    var queue = FusionQueuePolicy()
    let ids = (0..<4).map { _ in UUID() }

    #expect(queue.enqueue(ids[0], priority: .mic).isEmpty)
    #expect(queue.enqueue(ids[1], priority: .mic).isEmpty)
    #expect(queue.enqueue(ids[2], priority: .mic).isEmpty)
    #expect(queue.enqueue(ids[3], priority: .mic) == [ids[0]])
}

@Test func queueDropsOldestEvenIfItIsMic() {
    var queue = FusionQueuePolicy(capacity: 2)
    let mic = UUID()
    let w1 = UUID()
    let w2 = UUID()

    _ = queue.enqueue(mic, priority: .mic)
    _ = queue.enqueue(w1, priority: .watch)

    #expect(queue.enqueue(w2, priority: .watch) == [mic])
}

@Test func queueServesMicBeforeWatch() {
    var queue = FusionQueuePolicy()
    let watch = UUID()
    let mic = UUID()

    _ = queue.enqueue(watch, priority: .watch)
    _ = queue.enqueue(mic, priority: .mic)

    #expect(queue.next() == mic)
    #expect(queue.next() == watch)
    #expect(queue.next() == nil)
}

@Test func queueServesSamePriorityFirstInFirstOut() {
    var queue = FusionQueuePolicy()
    let a = UUID()
    let b = UUID()
    let c = UUID()

    _ = queue.enqueue(a, priority: .watch)
    _ = queue.enqueue(b, priority: .watch)
    _ = queue.enqueue(c, priority: .watch)

    #expect([queue.next(), queue.next(), queue.next()] == [a, b, c])
}

@Test func withdrawingRemovesOnlyTheWaitingRequestsAndKeepsTheRest() {
    var queue = FusionQueuePolicy()
    let a = UUID()
    let b = UUID()
    let c = UUID()
    let gone = UUID()
    _ = queue.enqueue(a, priority: .watch)
    _ = queue.enqueue(b, priority: .mic)
    _ = queue.enqueue(c, priority: .watch)

    #expect(Set(queue.withdraw([b, c, gone])) == [b, c])
    #expect(queue.next() == a)
    #expect(queue.next() == nil)
}
