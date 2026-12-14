import Foundation
import NotetakeCore
import NotetakeEngine

/// 確定済みの収録へのコマンド（話者の改名・統合、確定し直しの受け付け、起動時の確定の回復）。
/// 収録中かどうかは`ServeSession`だけが知るので、必要な分は引数で受け取る
struct FinalizedRecordingCommands: Sendable {
    let archive: SessionArchive
    let finalizer: FinalizeQueue
    let control: any ServeEventSink
    let outputDirectory: URL
    let deviceID: String

    func renameSpeaker(prefix: String, id: String, name: String) async {
        await editSpeakers(prefix: prefix) { archive, directory, device in
            try await archive.renameSpeaker(prefix: prefix, in: directory, device: device, id: id, name: name)
        }
    }

    func mergeSpeakers(prefix: String, from: String, into: String) async {
        await editSpeakers(prefix: prefix) { archive, directory, device in
            try await archive.mergeSpeakers(prefix: prefix, in: directory, device: device, from: from, into: into)
        }
    }

    /// 収録中の収録と、閉じ終えていない収録（`finishing`）は、まだ書き込み中なので確定し直せない
    func refinalize(prefix: String, speakers: Int?, currentPrefix: String?, finishing: Set<String>) async {
        guard prefix != currentPrefix, !finishing.contains(prefix) else {
            await control.send(.error("収録中の収録は確定し直せません"))
            return
        }
        await finalizer.refinalize(prefix: prefix, speakers: speakers)
    }

    /// 起動時に、確定していない収録を確定の順番待ちへ入れる
    func recoverFinalizations(recordingPrefix: String?) async {
        let scanned = FinalizeRecovery.scan()
        for error in scanned.errors {
            await control.send(.log("確定していない収録を調べられません: \(error)"))
        }
        await finalizer.recover(
            actions: FinalizeRecovery.actions(
                facts: scanned.facts, recordingPrefix: recordingPrefix, modelAvailable: await finalizer.fusionAvailable()),
            gaveUp: FinalizeRecovery.gaveUp(facts: scanned.facts, recordingPrefix: recordingPrefix))
    }

    private func editSpeakers(
        prefix: String,
        change: (SessionArchive, URL, String) async throws -> FinalizedEvent
    ) async {
        do {
            let event = try await change(archive, outputDirectory, deviceID)
            await control.send(.finalized(event))
            await finalizer.reportRecovery(event.prefix)
        } catch let error as SessionArchiveError {
            await control.send(.error(Self.message(for: error)))
        } catch {
            await control.send(.error("\(prefix): 話者を変えられません: \(error)"))
        }
    }

    private static func message(for error: SessionArchiveError) -> String {
        switch error {
        case .recording:
            return "収録中の話者は変えられません"
        case .notFinalized:
            return "確定済みの収録ではありません"
        case .missingTimed(let prefix):
            return "\(prefix)の記録が見つかりません"
        case .unknownSpeaker(let id):
            return "話者\(id)が見つかりません"
        }
    }
}
