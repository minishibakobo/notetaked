import Foundation
import NotetakeCore
import NotetakeEngine

/// iPhoneの収録ごとのライブ処理（lane 1本の`LiveRecordingSession`）を作り、app全体で1つの合成の入口（`FusionService`）を持つ。
/// mic収録の要求は`.mic`、Watch収録の要求は`.watch`の優先度で同じ待ち行列へ入る。
/// Watch収録は別の`LiveRecordingSession`をここから同時に作って動かす（`WatchRecordingIngest`が呼ぶ）。
/// 収録後の二段目（L3）と整形も同じ`fusion`を通るので、modelはappで1つになり、modelの呼び出しは譲り合う
@available(iOS 26, *)
final class MobileLiveSessionFactory: Sendable {
    /// 2系統の認識の資材を用意できなかった時などに、収録を始める前に利用者へ伝える文
    struct Preparation: Sendable {
        var mode: DualLiveRecognizer.Mode
        var notices: [String]
    }

    let fusion = FusionService(model: { FoundationModelFuser.makeIfAvailable() })
    /// iPhone appの認識の言語（mic収録・Watch収録のライブ処理で共通）
    static let locale = Locale(identifier: "ja-JP")

    /// 認識の資材を用意し、系統の数を決める。Sの資材が用意できなければ投げる。
    /// Dの資材が用意できなければ`.single`で始める。合成のmodelが使えなければ、合成なし（L1のまま）で動く
    func prepare(locale: Locale) async throws -> Preparation {
        try await SystemLiveRecognizer.ensureAssets(locale: locale)
        var mode = DualLiveRecognizer.Mode.dual
        var notices: [String] = []
        do {
            try await SystemLiveRecognizer.ensureDictationAssets(locale: locale)
        } catch {
            mode = .single
            notices.append("Dの資材を用意できないため、Sだけでライブの文字起こしをする: \(error)")
        }
        if !(await fusion.modelAvailable()) {
            notices.append(
                "合成のmodelが使えないため、合成なしで動かす（全ての発話をL1のまま残す）: "
                    + (FoundationModelFuser.unavailabilityReason() ?? "理由不明"))
        }
        return Preparation(mode: mode, notices: notices)
    }

    /// 1回の収録のライブ処理を作って始める。用語集は収録ごとに読み直す
    /// （設定の`glossary.json` + ownerの名前 + 過去の収録の`speakers.json`の話者名）。読めない用語集は空として続ける
    func open(
        prefix: String, source: Source, platform: Platform = .ios, owner: String, deviceID: String, deviceName: String, input: InputDevice,
        locale: Locale, mode: DualLiveRecognizer.Mode, precise: Bool,
        direction: (@Sendable (Int64, Int64) async -> Direction?)?
    ) async throws -> LiveRecordingSession {
        let glossary = GlossaryBuilder.load(
            glossaryURL: GlossaryStore.defaultURL, owner: owner, outputDirectory: MobileRecordingStore.documentsDirectory()
        ) { Diag.log("glossary: \($0)") }
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: glossary, mode: mode, precise: precise)
        let captureDirectory = MobileRecordingStore.captureDirectory(prefix: prefix)
        let lane = try SourceLane(
            configuration: .init(
                source: source, captureDirectory: captureDirectory, inputDevice: input,
                priority: source == .mic ? .mic : .watch, direction: direction),
            transcriber: transcriber)
        let session = try LiveRecordingSession(
            configuration: .init(
                prefix: prefix, outputDirectory: MobileRecordingStore.documentsDirectory(),
                sessionInfoDirectory: captureDirectory, platform: platform, deviceID: deviceID,
                deviceName: deviceName, owner: owner, glossary: glossary),
            lanes: [lane], archive: SessionArchive(), fusion: fusion)
        try await session.begin()
        return session
    }
}
