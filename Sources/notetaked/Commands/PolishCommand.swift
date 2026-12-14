import ArgumentParser
import Foundation
import NotetakeCore
import NotetakeEngine

struct Polish: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "polish",
        abstract: "Polish a <prefix>.timed.jsonl transcript into <prefix>.polished.md using Foundation Models"
    )

    @Argument(help: "Path to <prefix>.timed.jsonl")
    var timedPath: String

    @Option(name: .customLong("output"), help: "Output path for the polished markdown (default: <prefix>.polished.md)")
    var outputPath: String?

    @Option(name: .customLong("max-characters"), help: "Maximum characters per chunk")
    var maxCharacters: Int = PolishChunker.defaultMaxCharacters

    func run() async throws {
        #if canImport(FoundationModels)
        guard #available(macOS 26, *) else {
            throw ValidationError("polish requires macOS 26 or later")
        }
        try await runPolish()
        #else
        throw ValidationError("FoundationModels framework is unavailable on this platform")
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26, *)
    private func runPolish() async throws {
        let timedURL = URL(fileURLWithPath: timedPath)
        do {
            let outputURL = try await Polisher.polishFile(
                timedURL: timedURL, outputURL: resolvedOutputURL(timedURL: timedURL), maxCharacters: maxCharacters)
            print(outputURL.path)
        } catch let error as Polisher.PolishError {
            switch error {
            case .unavailable(let reason): throw ValidationError("Foundation Models unavailable: \(reason)")
            case .noSession: throw ValidationError("no session record in \(timedPath)")
            }
        }
    }

    private func resolvedOutputURL(timedURL: URL) -> URL {
        if let outputPath {
            return URL(fileURLWithPath: outputPath)
        }
        let suffix = ".timed.jsonl"
        let filename = timedURL.lastPathComponent
        if filename.hasSuffix(suffix) {
            let prefix = String(filename.dropLast(suffix.count))
            return timedURL.deletingLastPathComponent().appendingPathComponent("\(prefix).polished.md")
        }
        return URL(fileURLWithPath: timedPath + ".polished.md")
    }
    #endif
}
