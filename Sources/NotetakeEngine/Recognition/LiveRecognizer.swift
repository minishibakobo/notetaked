import AVFoundation
import Foundation
import NotetakeCore

/// 1系統のライブ認識。`SpeechTranscriber`・`DictationTranscriber`の実体と、
/// Speechが動かない環境（iOSシミュレーター）のテストで使う固定の結果を流す偽物を同じ形で扱うための継ぎ目。
/// 結果の時刻は、`feed`の`sampleTime`を原点0とするms。
public protocol LiveRecognizer: Sendable {
    var inputFormat: AVAudioFormat { get }
    /// 入力を受け始める。結果は返したstreamで流れ、`finish()`か`cancel()`の後に閉じる
    func start() async throws -> AsyncStream<TranscriptPiece>
    func feed(_ buffer: sending AVAudioPCMBuffer, at sampleTime: AVAudioFramePosition) async
    /// 入力を閉じて確定を待つ。待ちは有限（実体は5秒で見切る）
    func finish() async throws
    /// 確定していない発話を待たずに終える
    func cancel() async
}
