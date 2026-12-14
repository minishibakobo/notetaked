import SwiftUI
import NotetakeCore

/// `Settings`シーンで表示する設定画面。保存先・自分の名前・自動で区切る間隔を編集する。
/// 自分の名前と自動で区切る間隔は、キー入力ごとではなく確定（Enter/フォーカス喪失/ウィンドウを閉じる）時に
/// のみ`appModel`へ反映する。`--owner`はdaemonの起動引数に含まれるため、確定していない値で毎回daemonを
/// 再起動しないようにするため。間隔は`RotationSchedule.normalizedIntervalHours`で正規化してから反映する。
/// 用語集は1行1語で、保存ボタンかウィンドウを閉じる時に保存する。serveは収録ごとに読み直すので、再起動はしない。
struct SettingsView: View {
    @Bindable var appModel: AppModel
    @State private var ownerNameDraft: String = ""
    @FocusState private var ownerNameFieldFocused: Bool
    @State private var rotationIntervalDraft: String = ""
    @FocusState private var rotationFieldFocused: Bool
    @State private var glossaryDraft: String = ""
    @State private var glossarySaved: String = ""

    var body: some View {
        Form {
            LabeledContent("保存先") {
                HStack {
                    Text(appModel.outputDirectory?.path ?? "未設定")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer()
                    Button("選択…") { chooseOutputDirectory() }
                }
            }
            TextField("自分の名前", text: $ownerNameDraft)
                .focused($ownerNameFieldFocused)
                .onSubmit { commitOwnerName() }
            LabeledContent("自動で区切る間隔") {
                HStack {
                    TextField("", text: $rotationIntervalDraft)
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .focused($rotationFieldFocused)
                        .onSubmit { commitRotationInterval() }
                    Text("時間（0で区切らない）")
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("用語集（1行に1語）")
                TextEditor(text: $glossaryDraft)
                    .font(.body)
                    .frame(minHeight: 96)
                    .border(Color.secondary.opacity(0.4))
                HStack {
                    Text("文字起こしの合成で、表記をこの語に寄せます。次の収録から反映します。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("保存") { commitGlossary() }
                        .disabled(glossaryDraft == glossarySaved)
                }
                if let error = appModel.glossary.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .onAppear {
            ownerNameDraft = appModel.ownerName
            rotationIntervalDraft = Self.formatHours(appModel.rotationIntervalHours)
            glossarySaved = appModel.glossary.text()
            glossaryDraft = glossarySaved
        }
        .onChange(of: ownerNameFieldFocused) { wasFocused, isFocused in
            if wasFocused, !isFocused {
                commitOwnerName()
            }
        }
        .onChange(of: rotationFieldFocused) { wasFocused, isFocused in
            if wasFocused, !isFocused {
                commitRotationInterval()
            }
        }
        .onDisappear {
            commitOwnerName()
            commitRotationInterval()
            commitGlossary()
        }
        .padding()
        .frame(minWidth: 360)
    }

    private func commitGlossary() {
        guard glossaryDraft != glossarySaved else { return }
        appModel.glossary.save(lines: glossaryDraft)
        // 保存に失敗した時は下書きを残し、保存済みの内容と食い違ったままにして保存ボタンを生かす
        if appModel.glossary.error == nil {
            glossarySaved = glossaryDraft
        }
    }

    private func commitOwnerName() {
        guard ownerNameDraft != appModel.ownerName else { return }
        appModel.ownerName = ownerNameDraft
        appModel.ensureDaemon()
    }

    private func commitRotationInterval() {
        guard let value = Double(rotationIntervalDraft.trimmingCharacters(in: .whitespaces)) else {
            rotationIntervalDraft = Self.formatHours(appModel.rotationIntervalHours)
            return
        }
        let normalized = RotationSchedule.normalizedIntervalHours(value)
        if normalized != appModel.rotationIntervalHours {
            appModel.rotationIntervalHours = normalized
        }
        rotationIntervalDraft = Self.formatHours(normalized)
    }

    /// 24→"24"、0.05→"0.05"のように、末尾の".0"を持たない簡潔な文字列にする。
    private static func formatHours(_ hours: Double) -> String {
        var text = String(hours)
        if text.hasSuffix(".0") {
            text.removeLast(2)
        }
        return text
    }

    private func chooseOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = appModel.outputDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        appModel.outputDirectory = url
        appModel.ensureDaemon()
    }
}
