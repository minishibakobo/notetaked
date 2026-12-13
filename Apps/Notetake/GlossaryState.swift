import Foundation
import NotetakeCore

/// 設定の用語集（1行1語）の読み書きと、失敗した理由の表示。収録の状態とは関わらない
@MainActor
@Observable
final class GlossaryState {
    /// 読み書きに失敗した理由。成功すれば消える
    private(set) var error: String?

    /// 設定の用語集（1行1語）。ファイルが無ければ空
    func text() -> String {
        do {
            error = nil
            return GlossaryStore.lines(from: try GlossaryStore.readTerms(from: GlossaryStore.defaultURL))
        } catch {
            self.error = "用語集を読めません: \(error.localizedDescription)"
            return ""
        }
    }

    /// 1行1語の入力を保存する。serveは用語集を収録の始めと二段目の始めに引き直すので、再起動はせず、次の収録から反映する
    /// （再起動すると、serveが持つ収録後の確定を中断してしまう）。読めない既存のファイルは上書きしない
    func save(lines text: String) {
        let terms = GlossaryStore.terms(fromLines: text)
        do {
            guard terms != (try GlossaryStore.readTerms(from: GlossaryStore.defaultURL)) else { return }
            try GlossaryStore.writeTerms(terms, to: GlossaryStore.defaultURL)
            error = nil
        } catch {
            self.error = "用語集を保存できません: \(error.localizedDescription)"
        }
    }
}
