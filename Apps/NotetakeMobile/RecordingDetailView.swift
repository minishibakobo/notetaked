import NotetakeCore
import NotetakeEngine
import SwiftUI

/// 収録1つの画面。確定した`final.md`の表示と共有、話者の名前付け、人数を指定した確定し直し、整形（`polished.md`）を置く
struct RecordingDetailView: View {
    let entry: RecordingEntry
    let finalizer: MobileFinalizer

    @State private var finalText = ""
    @State private var polishedText: String?
    @State private var speakers: [SpeakersFile.Speaker] = []
    @State private var notices: [String] = []
    @State private var specifiesSpeakers = false
    @State private var speakerCount = 2
    @State private var renameError: String?
    @State private var hasRawAudio: Bool
    @State private var finalizedRun: Int?

    init(entry: RecordingEntry, finalizer: MobileFinalizer) {
        self.entry = entry
        self.finalizer = finalizer
        _hasRawAudio = State(initialValue: entry.hasRawAudio)
        _finalizedRun = State(initialValue: entry.finalizedRun)
    }

    private var prefix: String { entry.prefix }
    /// 一覧の取得時点の`entry`に、今の生音声の有無と確定の回を重ねたもの。生音声は7日を過ぎると消えるので、
    /// `reload()`で取り直す（bodyの評価のたびにDocuments全体を走査しない）
    private var current: RecordingEntry {
        var copy = entry
        copy.hasRawAudio = hasRawAudio
        copy.finalizedRun = finalizedRun
        return copy
    }

    var body: some View {
        Form {
            statusSection
            if !speakers.isEmpty {
                speakersSection
            }
            if finalizer.canRefinalize(current) {
                refinalizeSection
            } else if finalizer.isQueuedRefinalize(prefix) {
                Section {
                    Button("確定し直しを取り消す", role: .cancel) { finalizer.cancelRefinalize(prefix: prefix) }
                }
            }
            polishSection
            Section("final.md") {
                if finalText.isEmpty {
                    Text("発話はありません").foregroundStyle(.secondary)
                } else {
                    Text(finalText).textSelection(.enabled)
                }
            }
            if let polishedText, !polishedText.isEmpty {
                Section("polished.md（整形）") {
                    Text(polishedText).textSelection(.enabled)
                }
            }
        }
        .navigationTitle(entry.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { shareMenu }
        }
        .task(id: finalizer.revision) { await reload() }
    }

    // MARK: - 状態

    private var statusSection: some View {
        Section("状態") {
            Text(finalizer.statusText(prefix: prefix, entry: current))
            if let fraction = finalizer.progress[prefix], let state = finalizer.state(of: prefix),
                state.phase == .running
            {
                ProgressView(value: fraction)
            }
            if let message = finalizer.messages[prefix] {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(notices, id: \.self) { notice in
                Text(notice).font(.footnote).foregroundStyle(.orange)
            }
        }
    }

    // MARK: - 話者

    private var speakersSection: some View {
        Section {
            ForEach(speakers, id: \.id) { speaker in
                SpeakerNameRow(speaker: speaker, enabled: !finalizer.isBusy(prefix)) { name in
                    do {
                        try await finalizer.rename(prefix: prefix, id: speaker.id, name: name)
                        renameError = nil
                    } catch {
                        renameError = "名前を保存できません: \(error)"
                    }
                }
            }
            if let renameError {
                Text(renameError).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("話者")
        } footer: {
            Text("名前を付けると、final.mdと過去の収録の用語集に反映されます。")
        }
    }

    // MARK: - 確定し直し

    private var refinalizeSection: some View {
        Section {
            Toggle("話者の人数を指定する", isOn: $specifiesSpeakers)
            if specifiesSpeakers {
                Stepper("人数: \(speakerCount)人", value: $speakerCount, in: 1...10)
            }
            Button("確定し直す") {
                finalizer.refinalize(prefix: prefix, speakers: specifiesSpeakers ? speakerCount : nil)
            }
        } header: {
            Text("確定し直し")
        } footer: {
            Text("生音声から文字起こしと話者分離をやり直します。生音声は確定から\(RawAudioRetention.days)日を過ぎると消え、その後は確定し直せません。")
        }
    }

    // MARK: - 整形

    private var polishSection: some View {
        Section {
            if let progress = finalizer.polisher.polishing[prefix] {
                HStack {
                    ProgressView()
                    Text("整形中（\(progress)）")
                }
            } else {
                Button(polishedText == nil ? "整形する" : "整形し直す") { finalizer.polish(prefix: prefix) }
                    .disabled(finalizer.isBusy(prefix) || finalText.isEmpty)
            }
            if let error = finalizer.polisher.errors[prefix] {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("整形")
        } footer: {
            Text("端末上のモデルで、認識の誤りと言い淀みを直します。結果はpolished.mdに保存されます。")
        }
    }

    // MARK: - 共有

    @ViewBuilder
    private var shareMenu: some View {
        let finalURL = MobileRecordingStore.fileURL(prefix: prefix, suffix: "final.md")
        let polishedURL = MobileRecordingStore.fileURL(prefix: prefix, suffix: "polished.md")
        if let finalURL, let polishedURL {
            Menu {
                ShareLink("final.md", item: finalURL)
                ShareLink("polished.md", item: polishedURL)
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
        } else if let url = finalURL ?? polishedURL {
            ShareLink(item: url)
        }
    }

    private func reload() async {
        finalText = MobileRecordingStore.text(prefix: prefix, suffix: "final.md") ?? ""
        polishedText = MobileRecordingStore.text(prefix: prefix, suffix: "polished.md")
        let file = await finalizer.speakersFile(prefix: prefix)
        speakers = file?.speakers ?? []
        finalizedRun = file?.run
        hasRawAudio = StandaloneFinalizer.hasRawAudio(prefix: prefix, captureRoot: MobileRecordingStore.captureRoot())
        notices = await finalizer.notices(prefix: prefix)
    }
}

/// 話者1人の名前の入力。確定（returnか欄を離れた時）で保存する。空にすると名前を取り消す
private struct SpeakerNameRow: View {
    let speaker: SpeakersFile.Speaker
    let enabled: Bool
    let save: (String) async -> Void

    @State private var name: String
    @FocusState private var focused: Bool

    init(speaker: SpeakersFile.Speaker, enabled: Bool, save: @escaping (String) async -> Void) {
        self.speaker = speaker
        self.enabled = enabled
        self.save = save
        _name = State(initialValue: speaker.name ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(SpeakerLabel.defaultName(for: speaker.id), text: $name)
                .focused($focused)
                .disabled(!enabled)
                .submitLabel(.done)
                .onSubmit { commit() }
                .onChange(of: focused) { _, isFocused in
                    if !isFocused { commit() }
                }
            Text("\(DurationLabel.text(seconds: speaker.speechSeconds))　\(speaker.excerpt)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private func commit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (speaker.name ?? "") else { return }
        Task { await save(trimmed) }
    }
}
