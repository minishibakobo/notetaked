import Foundation
import NotetakeCore

/// micかsystemの音声を取り込み、`CaptureSink`へ渡す。開始の失敗や途中の停止は投げずに
/// `noteState`で伝え、自分で再開を試みる
protocol SourceCapture: AnyObject, Sendable {
    func start(into sink: any CaptureSink) async
    func stop() async
}
