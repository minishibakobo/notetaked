import NotetakeCore
import SwiftUI

/// 用語集の編集。1行に1語で、保存先は`Application Support/Notetake/glossary.json`（Macの設定Windowと同じ）。
/// 収録ごとに読み直すので、保存すれば次の収録から効く（再起動は要らない）
struct GlossarySettingsView: View {
    @State private var draft = ""
    @State private var saved = ""
    @State private var error: String?
    /// 読めなかった時に保存すると、壊れた既存のファイルを空で上書きしてしまうため、保存を止める
    @State private var loaded = false

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draft)
                    .frame(minHeight: 240)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("用語集（1行に1語）")
            } footer: {
                Text("文字起こしの合成で、表記をこの語に寄せます。次の収録から反映します。")
            }

            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("用語集")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { commit() }
                    .disabled(!loaded || draft == saved)
            }
        }
        .onAppear(perform: load)
        .onDisappear(perform: commit)
    }

    private func load() {
        do {
            saved = GlossaryStore.lines(from: try GlossaryStore.readTerms(from: GlossaryStore.defaultURL))
            draft = saved
            loaded = true
            error = nil
        } catch {
            self.error = "用語集を読めません: \(error.localizedDescription)"
        }
    }

    /// 保存に失敗した時は下書きを残し、保存済みの内容と食い違ったままにして保存ボタンを生かす
    private func commit() {
        guard loaded, draft != saved else { return }
        let terms = GlossaryStore.terms(fromLines: draft)
        do {
            try GlossaryStore.writeTerms(terms, to: GlossaryStore.defaultURL)
            saved = draft
            error = nil
        } catch {
            self.error = "用語集を保存できません: \(error.localizedDescription)"
        }
    }
}
