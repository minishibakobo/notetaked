import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine

#if canImport(Speech)
import Speech
#endif

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Run the resident transcription daemon, controlled over stdin/stdout NDJSON"
    )

    @Option(name: .customLong("output"), help: "Directory to write session files into")
    var outputDirectory: String

    @Option(name: .customLong("owner"), help: "Owner label for the local (mic) speaker")
    var owner: String

    @Option(name: .customLong("source"), help: "Audio source: mic, system, or both")
    var source: String = "mic"

    @Option(name: .customLong("locale"), help: "BCP-47 locale to transcribe with")
    var locale: String = "ja-JP"

    @Option(name: .customLong("control"), help: "Control channel: stdio")
    var control: String = "stdio"

    @Flag(name: .customLong("start"), help: "Start recording immediately on launch")
    var startImmediately = false

    @Option(
        name: .customLong("input-device"),
        help: "Pin mic input to this device UID if connected (optional; falls back to OS default)")
    var inputDeviceUID: String?

    @Option(
        name: .customLong("glossary"),
        help: "Glossary JSON (terms for the fusion LLM). Defaults to ~/Library/Application Support/Notetake/glossary.json")
    var glossaryPath: String?

    func run() async throws {
        #if canImport(Speech)
        guard #available(macOS 26, iOS 26, *) else {
            throw ValidationError("serve requires macOS 26 or later")
        }
        guard control == "stdio" else {
            throw ValidationError("--control must be stdio")
        }
        guard let sourceOption = ServeSession.SourceOption(rawValue: source) else {
            throw ValidationError("--source must be mic, system, or both")
        }
        try await runServe(sourceOption: sourceOption)
        #else
        throw ValidationError("Speech framework is unavailable on this platform")
        #endif
    }

    #if canImport(Speech)
    /// 用語集は、設定の`glossary.json`の用語と、ownerと過去の収録の話者の名前。収録の始めと二段目の始めに引き直す。
    /// 読めない用語集は空として続け、理由をstderr（serve.log）へ出す
    private static func glossaryProvider(glossaryURL: URL, owner: String, outputDirectory: URL) -> @Sendable () -> Glossary {
        {
            GlossaryBuilder.load(glossaryURL: glossaryURL, owner: owner, outputDirectory: outputDirectory) { reason in
                FileHandle.standardError.write(Data("serve: \(reason)\n".utf8))
            }
        }
    }

    @available(macOS 26, iOS 26, *)
    private func runServe(sourceOption: ServeSession.SourceOption) async throws {
        let outputURL = URL(fileURLWithPath: outputDirectory)
        try FileManager.default.createDirectory(
            at: outputURL, withIntermediateDirectories: true)

        // 音声の資産の確認には数秒かかることがある。その間にappがハングと判定しないよう、先に心拍を書く
        try? Heartbeat.write(to: CaptureStatePaths.processHeartbeatURL)

        let selectedLocale = Locale(identifier: locale)
        try await SystemLiveRecognizer.ensureAssets(locale: selectedLocale)
        // Dの資材（OSが管理するSpeechの資材）。無くてもSだけで動かす
        var liveMode = DualLiveRecognizer.Mode.dual
        var startupLogs: [String] = []
        do {
            try await SystemLiveRecognizer.ensureDictationAssets(locale: selectedLocale)
        } catch {
            liveMode = .single
            startupLogs.append("Dの資材を用意できないため、Sだけでライブの文字起こしをする: \(error)")
        }

        guard let executable = Bundle.main.executableURL else {
            throw ValidationError("cannot locate the notetaked executable to run finalize")
        }
        let localeIdentifier = selectedLocale.identifier
        let device = DeviceIdentity.load()
        let archive = SessionArchive()
        let stdioControl = StdioControl()
        let glossaryURL = glossaryPath.map { URL(fileURLWithPath: $0) } ?? GlossaryStore.defaultURL
        let glossaryProvider = Self.glossaryProvider(glossaryURL: glossaryURL, owner: owner, outputDirectory: outputURL)
        let fusion = FusionService(model: { FoundationModelFuser.makeIfAvailable() })
        if !(await fusion.modelAvailable()) {
            startupLogs.append(
                "合成のmodelが使えないため、合成なしで動かす（全ての発話をL1のまま残す）: "
                    + (FoundationModelFuser.unavailabilityReason() ?? "理由不明"))
        }
        let finalizer = FinalizeQueue(
            dependencies: FinalizeQueue.Dependencies(
                archive: archive, deviceID: device.id, rawBase: URL(fileURLWithPath: NSTemporaryDirectory()),
                runChild: { directory, run, speakers, onLine in
                    var arguments = ["finalize", directory.path, "--run", "\(run)", "--locale", localeIdentifier]
                    if let speakers {
                        arguments += ["--speakers", "\(speakers)"]
                    }
                    try await FinalizeProcess.run(executable: executable, arguments: arguments, onLine: onLine)
                },
                readActual: { try? JSONFile.read(CaptureActualState.self, from: CaptureStatePaths.captureActualURL) },
                now: Date.init,
                sleep: { try await Task.sleep(for: .seconds($0)) },
                emit: { await stdioControl.send($0) },
                fusion: fusion, glossary: glossaryProvider))
        let liveConfig = ServeSession.LiveConfig(mode: liveMode, fusion: fusion, glossary: glossaryProvider)
        let session = ServeSession(
            outputDirectory: outputURL, owner: owner, sourceOption: sourceOption,
            locale: selectedLocale, control: stdioControl, device: device,
            archive: archive, finalizer: finalizer, inputDeviceUID: inputDeviceUID,
            liveConfig: liveConfig, files: DiskCaptureStateFiles(),
            liveFactory: SystemServeLiveFactory(
                outputDirectory: outputURL, owner: owner, sourceOption: sourceOption, locale: selectedLocale,
                device: device, archive: archive, liveConfig: liveConfig))

        await stdioControl.send(
            .status(StatusEvent(recording: false, sources: [], outputDirectory: outputURL.path)))
        for line in startupLogs {
            await stdioControl.send(.log(line))
        }

        await session.resumeIfRecording()
        await session.recoverFinalizations()

        let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigintSource.setEventHandler {
            Task {
                await session.handle(.quit)
                Foundation.exit(0)
            }
        }
        signal(SIGINT, SIG_IGN)
        sigintSource.resume()

        // アプリ側がterminate()の締め切りでProcess.terminate()（SIGTERM）に切り替えた場合も、
        // SIGINTと同じ経路でcleanにstopしてからexitする
        let sigtermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigtermSource.setEventHandler {
            Task {
                await session.handle(.quit)
                Foundation.exit(0)
            }
        }
        signal(SIGTERM, SIG_IGN)
        sigtermSource.resume()

        let heartbeatTask = Task {
            while !Task.isCancelled {
                try? Heartbeat.write(to: CaptureStatePaths.processHeartbeatURL)
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        defer { heartbeatTask.cancel() }

        await stdioControl.send(.log("serve ready"))

        if startImmediately {
            await session.handle(.start)
        }

        for await command in await stdioControl.commands() {
            if case .quit = command {
                await session.handle(.quit)
                return
            }
            await session.handle(command)
        }

        // stdin reached EOF: behave as quit
        await session.handle(.quit)
    }
    #endif
}
