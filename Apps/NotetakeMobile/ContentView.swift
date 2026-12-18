import NotetakeCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: MobileModel

    var body: some View {
        NavigationStack {
            Form {
                Section("状態") {
                    StatusArea(model: model)
                    LabeledContent("Watch", value: "\(model.watchStreams) stream")
                }

                Section("収録") {
                    Button(model.isRecording ? "収録中（タップで終了）" : "収録開始") {
                        if model.isRecording {
                            model.stopRecording()
                        } else {
                            model.startRecording()
                        }
                    }
                    if model.isRecording {
                        Button("区切る") { model.rotateRecording() }
                    }
                }

                if model.isRecording || !model.utterances.isEmpty {
                    Section("ライブ") {
                        LiveTranscriptSection(utterances: model.utterances, volatileText: model.volatileText)
                    }
                }

                Section("収録の一覧") {
                    if model.recordings.isEmpty {
                        Text("収録はまだありません")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.recordings) { entry in
                        NavigationLink {
                            RecordingDetailView(entry: entry, finalizer: model.finalizer)
                        } label: {
                            RecordingRow(
                                entry: entry,
                                status: model.finalizer.statusText(prefix: entry.prefix, entry: entry))
                        }
                    }
                }

                Section("Watch") {
                    WatchStatusSection(model: model)
                }

                Section("Watch受信モード") {
                    Toggle(
                        "Watch受信モード",
                        isOn: Binding(
                            get: { model.listeningMode.enabled },
                            set: { model.setListeningMode(enabled: $0) }))
                    Text("無音を流して背面で待ち受けます。電池を使います（12時間で自動で切れます）。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("自分の名前") {
                    TextField("名前", text: $model.settings.ownerName)
                }

                Section("用語集") {
                    NavigationLink("用語集を編集") { GlossarySettingsView() }
                }

                if let error = model.lastError {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Notetake")
            .refreshable { model.refreshRecordings() }
            // 確定の完了・生音声の削除で一覧の状態が変わる
            .onChange(of: model.finalizer.revision) { model.refreshRecordings() }
        }
    }
}

/// ライブ表示。L1で出た発話を直す表示（同じ行の文が替わり、印を付ける）の作りは残すが、iPhoneはライブの合成を止めているので今は印が付かない。末尾にL0（暫定）を出す
private struct LiveTranscriptSection: View {
    let utterances: [Utterance]
    let volatileText: String

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        ForEach(utterances) { utterance in
            HStack(alignment: .top, spacing: 8) {
                Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: Double(utterance.start) / 1000)))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Text(utterance.text)
                if let before = utterance.l1Text {
                    Image(systemName: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.tint)
                        .accessibilityLabel("直した文（直す前: \(before)）")
                }
            }
        }
        if !volatileText.isEmpty {
            Text(volatileText)
                .italic()
                .foregroundStyle(.secondary)
        }
    }
}

private struct RecordingRow: View {
    let entry: RecordingEntry
    let status: String

    /// prefixの端末の印（`iphone` / `watch`）から出す、収録した端末の名前。Macの収録は印が無い
    private var deviceLabel: String? {
        switch entry.deviceMark {
        case "iphone": return "iPhone"
        case "watch": return "Watch"
        case let mark?: return mark
        case nil: return nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title)
            Text(deviceLabel.map { "\($0)　\(status)" } ?? status)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
