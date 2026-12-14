import Foundation

/// 取り消しの判定。確定処理の継続が打ち切られた時に、SpeechAnalyzerやFluidAudio（CoreML）は
/// `CancellationError`ではなく自分のerror型で取り消しを返しうる。型だけで見分けると、取り消しが失敗や縮退に化けるため、
/// 取り消された文脈（`Task.isCancelled`）で投げられたerrorも取り消しとして扱う
public enum CancellationJudge {
    public static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || Task.isCancelled
    }
}
