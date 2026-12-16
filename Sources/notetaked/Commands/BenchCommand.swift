import ArgumentParser
import Foundation

/// 同じ音声（WAV）を複数の認識器へ流し、到着時刻つきの結果を`scripts/measure/score.rb`が読むtsvで書く。
/// 速報S・確定S・Dを同時に動かした時の遅れと止まりも測る
struct Bench: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bench",
        abstract: "Feed one WAV to several recognizers at once and record when each result arrives",
        discussion: """
            `--engines`（カンマ区切り。同時に起動し、同じ音を同じ時刻に渡す）:
            `s-fast`: SpeechTranscriberの既定（volatile + fast。今のライブのS）。
            `s-precise`: SpeechTranscriberをvolatileだけで。
            `dictation`: DictationTranscriber（今のD）。
            `s-batch`: SpeechTranscriberを暫定なしで（今のL3の一段目と同じ設定）。
            `sf-ondevice`: 旧来のSFSpeechRecognizerを端末の中だけで（サーバーへ落とさない。初回に音声認識の許可が要る）。
            既定の`--realtime`は100msの小片を、その100msが経過してから渡し、音声の終わりの後は無音を実時間で流す。
            最後の結果から3秒何も届かなければ打ち切る（上限は音声の終わりから20秒）。打ち切りの後の`finish()`で出た確定は`kind=forced`。
            `--fast-feed`は待たずに全部渡す。遅れは意味を持たないので字の比較だけに使う。
            `<out-dir>/<engine>.tsv`へ`kind received_ms start_ms end_ms speaker text`を書く。標準出力は本文を含まない要約だけ。
            """
    )

    @Argument(help: "16kHz mono WAV file")
    var audioFile: String

    @Option(help: "Comma separated engines: s-fast, s-precise, dictation, s-batch, sf-ondevice")
    var engines: String

    @Option(name: .customLong("out-dir"), help: "Directory the <engine>.tsv files are written to")
    var outDir: String

    @Option(help: "BCP-47 locale to transcribe with")
    var locale: String = "ja-JP"

    @Flag(help: "Feed each 100ms chunk after that 100ms has elapsed (default)")
    var realtime = false

    @Flag(name: .customLong("fast-feed"), help: "Feed everything without waiting")
    var fastFeed = false

    func run() async throws {
        guard !(realtime && fastFeed) else {
            throw ValidationError("--realtime and --fast-feed cannot be combined")
        }
        let names = try BenchEngineName.parse(engines)
        #if canImport(Speech)
        guard #available(macOS 26, iOS 26, *) else {
            throw ValidationError("bench requires macOS 26 or later")
        }
        let samples = try EvalAudio.loadSamples(url: URL(fileURLWithPath: audioFile))
        try await BenchRunner.run(
            samples: samples, engines: names, locale: Locale(identifier: locale),
            realtime: !fastFeed, outDir: URL(fileURLWithPath: outDir))
        #else
        throw ValidationError("Speech framework is unavailable on this platform")
        #endif
    }
}
