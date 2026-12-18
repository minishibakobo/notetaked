import Foundation
import NotetakeCore
import NotetakeEngine

/// iPhoneの収録ごとのライブ処理（lane 1本の`LiveRecordingSession`）を作り、app全体で1つの合成の入口（`FusionService`）を持つ。
/// ライブは速報Sの1本で、ライブの合成は行わない。laneの`.mic`・`.watch`の優先度はライブの合成の待ち行列でだけ使うので、iPhoneでは効かない
/// Watch収録は別の`LiveRecordingSession`をここから同時に作って動かす（`WatchRecordingIngest`が呼ぶ）。
/// 収録後の二段目（L3）と整形も同じ`fusion`を通るので、modelはappで1つになり、modelの呼び出しは譲り合う
@available(iOS 26, *)
final class MobileLiveSessionFactory: Sendable {
    /// 停止後のL3の資材を用意できなかった時などに、収録を始める前に利用者へ伝える文
    struct Preparation: Sendable {
        var notices: [String]
    }

    let fusion = FusionService(model: { FoundationModelFuser.makeIfAvailable() })
    /// iPhone appの認識の言語（mic収録・Watch収録のライブ処理で共通）
    static let locale = Locale(identifier: "ja-JP")

    /// 認識の資材を用意する。Sの資材が用意できなければ投げる（ライブはSだけで動く）。
    /// Dの資材と合成のmodelはライブでは使わず、停止後のL3（`MobileFinalizer`の`.dual`の一括認識と二段目）のために先に用意する。
    /// Dの資材が用意できなくてもL3は止まらず、一括認識の中でもう一度用意を試し、それも失敗すればSだけで認識する。
    /// 合成のmodelが使えなければL3の二段目は合成せず、全ての発話を一括認識（一段目）の文のまま残す（modelが使えるようになれば、回復が合成し直す）
    func prepare(locale: Locale) async throws -> Preparation {
        try await SystemLiveRecognizer.ensureAssets(locale: locale)
        var notices: [String] = []
        do {
            try await SystemLiveRecognizer.ensureDictationAssets(locale: locale)
        } catch {
            notices.append("Dの資材を用意できないため、停止後のL3の一括認識でもう一度試し、使えなければSだけで認識する: \(error)")
        }
        if !(await fusion.modelAvailable()) {
            notices.append(
                "合成のmodelが使えないため、停止後のL3の二段目の合成を行わない（全ての発話を一括認識（一段目）の文のまま残す）: "
                    + (FoundationModelFuser.unavailabilityReason() ?? "理由不明"))
        }
        return Preparation(notices: notices)
    }

    /// 1回の収録のライブ処理を作って始める。用語集は収録ごとに読み直す
    /// （設定の`glossary.json` + ownerの名前 + 過去の収録の`speakers.json`の話者名）。読めない用語集は空として続ける
    func open(
        prefix: String, source: Source, platform: Platform = .ios, owner: String, deviceID: String, deviceName: String, input: InputDevice,
        locale: Locale,
        direction: (@Sendable (Int64, Int64) async -> Direction?)?
    ) async throws -> LiveRecordingSession {
        let glossary = GlossaryBuilder.load(
            glossaryURL: GlossaryStore.defaultURL, owner: owner, outputDirectory: MobileRecordingStore.documentsDirectory()
        ) { Diag.log("glossary: \($0)") }
        // Why not: D・確定S・ライブの合成は付けない。iPhone・Watchのライブは速報Sで追えることが役目で、
        // 最終版は停止後のL3が生音声から作り直す。3つとも端末の負荷を増やすだけで、L3の結果を変えない
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: glossary, mode: .single, precise: false)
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
                deviceName: deviceName, owner: owner, glossary: glossary, liveFusion: false),
            lanes: [lane], archive: SessionArchive(), fusion: fusion)
        try await session.begin()
        return session
    }
}
