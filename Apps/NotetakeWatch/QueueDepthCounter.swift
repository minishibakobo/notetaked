import Foundation
import Synchronization

/// tapが積んだ未処理のbuffer数。tapのclosure（audio thread）は`yield`の直前に`increment()`だけを呼び、
/// feedTaskがbufferを受けたら`decrement()`する。ロックを取らずにaudio threadから触れるよう`Atomic`にする
final class QueueDepthCounter: Sendable {
    private let count = Atomic<Int>(0)

    func increment() {
        count.add(1, ordering: .relaxed)
    }

    func decrement() {
        count.subtract(1, ordering: .relaxed)
    }

    var value: Int {
        count.load(ordering: .relaxed)
    }
}
