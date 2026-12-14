import Foundation

/// 登録した仕事を、登録した順に1つずつ裏で行う。`enqueue`は仕事を待たずに戻る。
/// serveの収録の「閉じる」と「始める」を、同じ`SessionArchive`を使う都合で直列にしつつ、
/// 停止・区切りの応答（望む状態の書き込みと`.status`）が、閉じる側の待ち（文字起こしの出し切りなど）に引きずられないようにする
actor SerialWork {
    private var tail: Task<Void, Never>?

    func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = tail
        tail = Task {
            await previous?.value
            await work()
        }
    }

    /// 呼んだ時点までに登録した仕事が、全て終わるまで待つ
    func waitUntilIdle() async {
        await tail?.value
    }
}
