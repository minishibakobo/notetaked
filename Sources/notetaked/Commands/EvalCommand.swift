import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine

#if canImport(Speech)
@preconcurrency import AVFoundation
import Speech
#endif

/// 層（L0暫定 / L1確定 / L2合成 / L3収録後の確定）ごとの文字誤り率（CER）と、結果が届くまでの時間を、同じ音声で測る。
/// 改修の前後で同じコマンドを回して値を比べるための物差し
struct Eval: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "eval",
        abstract: "Measure character error rate and time to first text per layer",
        discussion: """
            出力は1fixtureにつき `live-L0` `live-L1` `live-L2` `batch-L3-stage1` `batch-L3` `batch-L3-live` の6行。
            タブ区切りで `<fixture>\\t<layer>\\t<cer>\\t<firstTextMS>\\t<finalLagMS>\\t<emptyRefVolatileCount>`。
            `live-L0`: 最初の空でない暫定文（L0）が届くまでのms（firstTextMS）。cerは文を持たないので `-`。
            emptyRefVolatileCountは、正解が空のfixtureに届いた空でない暫定文の数（`live-L0`の行だけ。正解が空でなければ `-`）。
            liveは音声を実時間の速さで流し、終わった後も実時間で無音を流し続けて結果を待つ（上限は音声長+15秒。合成の結果が残る間は最大45秒延ばす）。待ち終えた時点までの結果だけを数える。
            `live-L1`: Sの確定（isFinal）をつないだ文のCER。
            firstTextMSは、fixtureの先頭を流し始めてから、最初の（空でない）結果、つまりL0（暫定）が届くまでの壁時計のms。
            音声の最初の発話開始からではない。
            finalLagMSは、音声の終わりから、最後の確定結果（L1）が届くまでのms。音声の終わりより前に届いていれば負。確定が無ければ `-`。
            `live-L2`: ライブの合成の結果（合成できなかった発話はL1の文）をつないだ文のCER。
            firstTextMS / finalLagMSは、合成の最初 / 最後の結果が届くまでのms（それぞれ流し始め / 音声の終わりから）。
            `batch-L3-stage1`: 収録後の2系統の一括認識（合成なし）の文のCER。
            `batch-L3`: そこへ二段目の合成をした文のCER。
            `batch-L3-live`: 本番の二段目と同じ規則（`LiveAwareStageTwo`）で、同じ音声を流したライブ（L1 / L2）の発話ごとの文を反映した文のCER。
            `batch-L3`の合成が不採用の発話のうち、時刻が1対1・多対1で対応するライブの文がある発話を、その文へ倒す。
            batchの時間の2列は `-`。
            `--repeat N`（N > 1）は、同じ測定をN回繰り返し、fixtureと層ごとに平均・最小・最大を出す。
            タブ区切りで `<fixture>\\t<layer>\\t<回数>\\t<cer平均>\\t<cer最小>\\t<cer最大>\\t<firstTextMSの平均・最小・最大の3列>\\t<finalLagMSの平均・最小・最大の3列>\\t<暫定文の数の平均>`。
            合成は端末上のFoundation Models。使えなければ（Apple Intelligenceが無効）合成せず、L2 / L3はL1相当になる。

            WAVの隣に正解の話者区間`<name>.rttm`があれば、話者分離の`diarize:<設定>`の行を足す。
            タブ区切りで`<fixture>\\t<layer>\\t<der>\\t<推定話者数>/<正解話者数>\\t<実時間の何倍か>`。
            derは正解の区間の境界の前後0.25秒を外した誤り率（FluidAudioの`DiarizationDER`）。
            実時間の何倍かは、modelの準備を含む壁時計で割った値。設定は既定で改修前の既定と今の既定。
            `--diarize-variant`（書式は`kind[:key=value,...]`）で足す。`--diarize-grid`で比較用の全設定を回す。
            """
    )

    @Argument(help: "16kHz mono WAV files. The reference text is read from the same path with the suffix swapped")
    var wavFiles: [String]

    @Option(help: "Suffix of the reference text file next to each WAV")
    var referenceSuffix: String = ".txt"

    @Option(help: "BCP-47 locale to transcribe with")
    var locale: String = "ja-JP"

    @Option(help: "Glossary JSON passed to the fusion model (terms / speakerNames). Defaults to none")
    var glossary: String?

    @Flag(help: "Print a JSON array instead of tab separated lines")
    var json = false

    @Option(help: "Repeat each transcription measurement N times and print mean / min / max per fixture and layer")
    var `repeat`: Int = 1

    @Option(
        name: .customLong("diarize-variant"),
        help: "Diarization setting to measure for WAVs with a .rttm, e.g. offline:threshold=0.8,speakers=ref (repeatable)")
    var diarizeVariants: [String] = []

    @Flag(name: .customLong("diarize-grid"), help: "Measure every diarization setting in the comparison grid")
    var diarizeGrid = false

    @Flag(
        name: .customLong("diarize-isolated"),
        help: "Run each diarization setting from scratch (model load included) instead of sharing one inference across settings")
    var diarizeIsolated = false

    func run() async throws {
        let transcribed = wavFiles.filter { hasFile($0, suffix: referenceSuffix) }
        let diarized = wavFiles.filter { hasFile($0, suffix: ".rttm") }
        guard !transcribed.isEmpty || !diarized.isEmpty else {
            throw ValidationError("none of the WAV files has a \(referenceSuffix) or .rttm next to it")
        }
        guard `repeat` >= 1 else { throw ValidationError("--repeat must be 1 or more") }
        var runs: [[EvalRow]] = []
        if !transcribed.isEmpty {
            #if canImport(Speech)
            guard #available(macOS 26, iOS 26, *) else {
                throw ValidationError("eval requires macOS 26 or later")
            }
            runs = try await measure(transcribed)
            #else
            throw ValidationError("Speech framework is unavailable on this platform")
            #endif
        }
        let diarizeRows = try await measureDiarization(diarized)
        let transcription = try renderTranscription(runs, json: json)
        if json {
            guard runs.isEmpty || diarizeRows.isEmpty else {
                throw ValidationError("--json prints one kind of row at a time. Pass only WAVs with a reference text or only WAVs with a .rttm")
            }
            print(diarizeRows.isEmpty ? transcription : try DiarizeEvalRow.render(diarizeRows, json: true))
        } else {
            let blocks = [transcription, try DiarizeEvalRow.render(diarizeRows, json: false)]
            print(blocks.filter { !$0.isEmpty }.joined(separator: "\n"))
        }
    }

    private func renderTranscription(_ runs: [[EvalRow]], json: Bool) throws -> String {
        guard !runs.isEmpty else { return "" }
        if `repeat` > 1 { return try EvalSummaryRow.render(EvalSummaryRow.summarize(runs), json: json) }
        return try EvalRow.render(runs.flatMap { $0 }, json: json)
    }

    private func hasFile(_ wav: String, suffix: String) -> Bool {
        FileManager.default.fileExists(atPath: URL(fileURLWithPath: wav).deletingPathExtension().path + suffix)
    }

    private func measureDiarization(_ files: [String]) async throws -> [DiarizeEvalRow] {
        var variants: [DiarizationVariant] = []
        for spec in diarizeVariants {
            guard let variant = DiarizationVariant(spec: spec) else {
                throw ValidationError("invalid --diarize-variant: \(spec)")
            }
            variants.append(variant)
        }
        if diarizeGrid { variants += DiarizationEval.grid }
        if variants.isEmpty { variants = [DiarizationEval.baseline, DiarizationEval.current] }
        var seen: Set<String> = []
        variants = variants.filter { seen.insert($0.label).inserted }

        var rows: [DiarizeEvalRow] = []
        for path in files {
            let url = URL(fileURLWithPath: path)
            let reference = RTTM.parse(
                try String(contentsOfFile: url.deletingPathExtension().path + ".rttm", encoding: .utf8))
            let announce: (DiarizationVariant) -> Void = { variant in
                FileHandle.standardError.write(Data("eval: \(url.lastPathComponent) diarize \(variant.label)\n".utf8))
            }
            let results: [DiarizationEval.Result]
            if diarizeIsolated {
                var isolated: [DiarizationEval.Result] = []
                for variant in variants {
                    announce(variant)
                    isolated.append(try await DiarizationEval.evaluate(variant: variant, wav: url, reference: reference))
                }
                results = isolated
            } else {
                results = try await DiarizationEval.evaluateMany(
                    variants: variants, wav: url, reference: reference, onStart: announce)
            }
            for (variant, result) in zip(variants, results) {
                rows.append(
                    DiarizeEvalRow(
                        fixture: url.deletingPathExtension().lastPathComponent, layer: "diarize:\(variant.label)",
                        der: result.score.der, speakers: result.score.estimatedSpeakers,
                        referenceSpeakers: result.score.referenceSpeakers, realtimeFactor: result.realtimeFactor,
                        missSeconds: result.score.missSeconds, falseAlarmSeconds: result.score.falseAlarmSeconds,
                        confusionSeconds: result.score.confusionSeconds))
            }
        }
        return rows
    }

    #if canImport(Speech)
    @available(macOS 26, iOS 26, *)
    private func measure(_ files: [String]) async throws -> [[EvalRow]] {
        let selectedLocale = Locale(identifier: locale)
        try await SystemLiveRecognizer.ensureAssets(locale: selectedLocale)
        try await SystemLiveRecognizer.ensureDictationAssets(locale: selectedLocale)
        let glossaryTerms = try glossary.map { try Glossary.load(from: URL(fileURLWithPath: $0)) } ?? Glossary()
        let model = FoundationModelFuser.makeIfAvailable()
        if model == nil {
            FileHandle.standardError.write(
                Data("eval: 合成のmodelが使えないため、L2 / L3は合成なし（\(FoundationModelFuser.unavailabilityReason() ?? "理由不明")）\n".utf8))
        }
        var runs: [[EvalRow]] = []
        for path in files {
            let url = URL(fileURLWithPath: path)
            let name = url.deletingPathExtension().lastPathComponent
            let reference = try String(
                contentsOfFile: url.deletingPathExtension().path + referenceSuffix, encoding: .utf8)
            let samples = try EvalAudio.loadSamples(url: url)
            for attempt in 1...`repeat` {
                let tag = `repeat` > 1 ? " (\(attempt)/\(`repeat`))" : ""
                FileHandle.standardError.write(Data("eval: \(name) live\(tag)\n".utf8))
                let live = try await EvalAudio.runLive(
                    samples: samples, locale: selectedLocale, glossary: glossaryTerms, model: model)
                FileHandle.standardError.write(Data("eval: \(name) batch\(tag)\n".utf8))
                let batch = try await EvalAudio.runBatch(
                    samples: samples, locale: selectedLocale, glossary: glossaryTerms, model: model,
                    live: live.utterances)
                runs.append(Self.rows(name: name, reference: reference, live: live, batch: batch))
            }
        }
        return runs
    }

    /// 1回の測定（live + batch）の6行
    @available(macOS 26, iOS 26, *)
    static func rows(name: String, reference: String, live: EvalAudio.LiveResult, batch: EvalAudio.BatchResult) -> [EvalRow] {
        func cer(_ text: String) -> Double { CharacterErrorRate.compute(reference: reference, hypothesis: text) }
        let referenceIsEmpty = reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return [
            EvalRow(
                fixture: name, layer: "live-L0", cer: nil, firstTextMS: live.firstVolatileMS, finalLagMS: nil,
                emptyRefVolatileCount: referenceIsEmpty ? live.volatileCount : nil),
            EvalRow(
                fixture: name, layer: "live-L1", cer: cer(live.l1Text), firstTextMS: live.firstTextMS,
                finalLagMS: live.finalLagMS),
            EvalRow(
                fixture: name, layer: "live-L2", cer: cer(live.l2Text), firstTextMS: live.firstFusedMS,
                finalLagMS: live.fusedLagMS),
            EvalRow(
                fixture: name, layer: "batch-L3-stage1", cer: cer(batch.stageOneText), firstTextMS: nil, finalLagMS: nil),
            EvalRow(fixture: name, layer: "batch-L3", cer: cer(batch.stageTwoText), firstTextMS: nil, finalLagMS: nil),
            EvalRow(
                fixture: name, layer: "batch-L3-live", cer: cer(batch.stageTwoLiveText), firstTextMS: nil, finalLagMS: nil),
        ]
    }
    #endif
}
