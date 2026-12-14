import CoreML
import Foundation
import NotetakeCore

/// 一段目の認識。SpeechとFluidAudioを呼ぶ本物と、Speechが使えない環境のテストで使う固定の結果の偽物を、同じ形で扱う継ぎ目
public struct FinalizeEngines: Sendable {
    public typealias Transcribe =
        @Sendable (_ source: MappedPCMSampleSource, _ progress: @escaping @Sendable (Double) -> Void) async throws ->
        [DualBatchRecognizer.Item]
    public typealias Diarize =
        @Sendable (_ source: MappedPCMSampleSource, _ speakers: Int?, _ progress: @escaping @Sendable (Double) -> Void)
        async throws -> OfflineSpeakerDiarization.Output

    public var transcribe: Transcribe
    public var diarize: Diarize

    public init(transcribe: @escaping Transcribe, diarize: @escaping Diarize) {
        self.transcribe = transcribe
        self.diarize = diarize
    }

    #if canImport(Speech)
    /// SpeechとFluidAudioの本物。Speechの資産が無ければここで取得する
    @available(macOS 26, iOS 26, *)
    public static func system(
        locale: Locale, glossary: Glossary, mode: DualLiveRecognizer.Mode,
        computeUnits: MLComputeUnits = OfflineSpeakerDiarization.defaultComputeUnits, log: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> FinalizeEngines {
        try await SystemLiveRecognizer.ensureAssets(locale: locale)
        return FinalizeEngines(
            transcribe: { source, progress in
                try await DualBatchRecognizer.transcribe(
                    source: source, locale: locale, glossary: glossary, mode: mode, log: log, progress: progress)
            },
            diarize: { source, speakers, progress in
                try await OfflineSpeakerDiarization.run(
                    source: source, speakers: speakers, computeUnits: computeUnits, progress: progress)
            })
    }

    /// iPhone向けの本物。`system`に、話者分離を使えない時の縮退を足す。
    /// 縮退した時は話者の区間が無いので、全ての発話がownerの発話になる。理由は`notice`へ渡す（本文を含めない）
    @available(macOS 26, iOS 26, *)
    public static func device(
        locale: Locale, glossary: Glossary, mode: DualLiveRecognizer.Mode, owner: String,
        computeUnits: MLComputeUnits = OfflineSpeakerDiarization.defaultComputeUnits,
        prepareDiarizer: (@Sendable () async throws -> Void)? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }, notice: @escaping @Sendable (String) -> Void
    ) async throws -> FinalizeEngines {
        let engines = try await system(locale: locale, glossary: glossary, mode: mode, computeUnits: computeUnits, log: log)
        return try await engines.withoutDiarizerFallback(
            owner: owner, prepare: prepareDiarizer ?? { try await OfflineSpeakerDiarization.ensureModels(computeUnits: computeUnits) },
            log: log, notice: notice)
    }
    #endif

    /// 話者分離のmodelを用意できない（通信できない等）、または話者分離が失敗した時に、話者分離なしで一段目を続ける形にする。
    /// 話者の区間が空なので全発話がownerになる。取り消し（`CancellationError`、または取り消された文脈で投げられたerror）は縮退せずそのまま投げる
    public func withoutDiarizerFallback(
        owner: String, prepare: @Sendable () async throws -> Void,
        log: @escaping @Sendable (String) -> Void = { _ in }, notice: @escaping @Sendable (String) -> Void
    ) async throws -> FinalizeEngines {
        let reason = "話者分離を行えないため、全ての発話を「\(owner)」として確定しました。通信できる時に「確定し直す」と話者を分けられます"
        do {
            try await prepare()
        } catch {
            // 継続の打ち切りで取得が中断された時に、縮退の通知を書かない
            if CancellationJudge.isCancellation(error) { throw error }
            log("話者分離のmodelを用意できません: \(error)")
            notice(reason)
            var degraded = self
            degraded.diarize = { _, _, progress in
                progress(1)
                return OfflineSpeakerDiarization.Output(turns: [], centroids: [:])
            }
            return degraded
        }
        var tolerant = self
        let diarize = self.diarize
        tolerant.diarize = { source, speakers, progress in
            do {
                return try await diarize(source, speakers, progress)
            } catch {
                if CancellationJudge.isCancellation(error) { throw error }
                log("話者分離に失敗しました: \(error)")
                notice(reason)
                progress(1)
                return OfflineSpeakerDiarization.Output(turns: [], centroids: [:])
            }
        }
        return tolerant
    }
}
