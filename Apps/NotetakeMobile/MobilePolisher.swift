import Foundation
import NotetakeCore
import NotetakeEngine

/// 収録の整形（`<prefix>.polished.md`）。端末上のFoundation Modelsで作る。収録ごとの進み具合と失敗の文を画面へ出す。
/// 確定が順番待ちか実行中の収録で行わない判断は、確定の状態を持つ`MobileFinalizer`が持つ
@MainActor
@Observable
final class MobilePolisher {
    /// 収録ごとの整形の進み具合の文
    private(set) var polishing: [String: String] = [:]
    private(set) var errors: [String: String] = [:]

    private let fusion: FusionService
    private let documents: URL

    /// - Parameter fusion: 二段目と整形が共有する、app全体で1つの`FusionService`
    init(fusion: FusionService, documents: URL) {
        self.fusion = fusion
        self.documents = documents
    }

    /// 整形を始める。同じ収録を整形中なら何もしない。終わったら（失敗でも）`onFinished`を呼ぶ
    func polish(prefix: String, onFinished: @escaping @MainActor () -> Void) {
        guard polishing[prefix] == nil else { return }
        polishing[prefix] = "準備中"
        errors[prefix] = nil
        let documents = documents
        let fusion = fusion
        Task { @MainActor [self] in
            do {
                try await Polisher.polishFile(
                    timedURL: SessionFiles.timedURL(prefix: prefix, directory: documents),
                    outputURL: Polisher.polishedURL(prefix: prefix, directory: documents),
                    // 二段目と同じ`FusionService`を通し、modelを同時に呼ばない
                    fusion: fusion,
                    progress: { done, total in
                        Task { @MainActor in
                            if self.polishing[prefix] != nil { self.polishing[prefix] = "\(done)/\(total)" }
                        }
                    },
                    log: { Diag.log("\(prefix): \($0)") })
            } catch {
                Diag.log("polish: \(prefix): \(error)")
                errors[prefix] = "整形に失敗しました: \(error)"
            }
            polishing[prefix] = nil
            onFinished()
        }
    }
}
