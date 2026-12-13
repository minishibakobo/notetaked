import Foundation
import NotetakeCore

/// 直前に完了した収録の整形（`notetaked polish`の子process）の実行と、その状態。
/// 「整形」ボタンの有効無効は`RecordingControls`が`isPolishing`と`lastFinishedPrefix`から決めるので、
/// 値はここで持ち、`AppModel`が`RecordingControls`へ渡す
@MainActor
@Observable
final class PolishModel {
    /// 直前に完了した収録（停止、または区切りで置き換えられた収録）のprefix。「整形」の対象
    var lastFinishedPrefix: String?
    /// 子processが実行中かどうか。多重起動防止
    private(set) var isPolishing = false

    /// `lastFinishedPrefix`の`timed.jsonl`を整形にかけ、`<prefix>.polished.md`を生成する。
    /// 多重起動は`isPolishing`で防ぐ。進み具合は`log`へ、失敗と回復は`errors`のkeyで伝える
    func start(outputDirectory: URL, errors: AppErrorModel, log: @escaping @MainActor (String) -> Void) {
        guard let prefix = lastFinishedPrefix else { return }
        guard let executable = Bundle.main.notetakedExecutableURL else {
            errors.set(key: AppErrorKey.polish, message: "notetakedの実行ファイルが見つかりません")
            return
        }
        do {
            try PolishProcessRunner.start(
                executable: executable,
                timedPath: outputDirectory.appendingPathComponent("\(prefix).timed.jsonl").path
            ) { [weak self] outcome in
                self?.isPolishing = false
                switch outcome {
                case .succeeded:
                    log("整形完了: \(prefix).polished.md")
                    errors.resolve(key: AppErrorKey.polish)
                case .failed(let status, let stderrTail):
                    errors.set(
                        key: AppErrorKey.polish, message: "整形に失敗しました (code \(status)): \(stderrTail)")
                }
            }
            isPolishing = true
            log("整形中: \(prefix)")
        } catch {
            errors.set(
                key: AppErrorKey.polish, message: "整形の起動に失敗しました: \(error.localizedDescription)")
        }
    }
}
