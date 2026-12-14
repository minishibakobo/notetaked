#if canImport(Speech)
import AVFoundation
import NotetakeCore
import Speech
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// fixtureの音声を実際のSpeech・FluidAudioで一括認識する。Speechが使えない環境（iOSシミュレーター）ではskipする
final class DualBatchRecognizerSpeechTests: XCTestCase {
    private let locale = Locale(identifier: "ja-JP")

    private func skipUnlessSpeechUsable() async throws {
        let speech = SystemLiveRecognizer.makeTranscriber(locale: locale)
        let dictation = SystemLiveRecognizer.makeDictationTranscriber(locale: locale)
        let target = locale.identifier(.bcp47)
        let speechInstalled = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == target }
        let dictationInstalled = await DictationTranscriber.installedLocales.contains { $0.identifier(.bcp47) == target }
        let speechFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [speech])
        let dictationFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [dictation])
        try XCTSkipUnless(
            SpeechTranscriber.isAvailable && speechInstalled && dictationInstalled && speechFormat != nil
                && dictationFormat != nil,
            "Speechが使えない環境（iOSシミュレーターなど）")
    }

    /// fixtureを16kHz monoのFloat32にした生音声（pcm）と、時刻の基準点を書いたsession directory
    private func sessionDirectory(fixture: String) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleToken.self)
        #endif
        let wav = try XCTUnwrap(bundle.url(forResource: fixture, withExtension: "wav", subdirectory: "Fixtures/eval"))
        let file = try AVAudioFile(forReading: wav)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        let converted = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat()).convert(input)
        let samples = Array(UnsafeBufferPointer(start: converted.floatChannelData![0], count: Int(converted.frameLength)))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try CapturePCM.encode(samples).write(to: CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: .mic))
        let anchor = try JSONEncoder().encode(CaptureMetaLine.anchor(CaptureAnchor(sample: 0, ms: 1_000_000)))
        try (anchor + Data([0x0A])).write(to: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: .mic))
        return directory
    }

    private func source(fixture: String) throws -> MappedPCMSampleSource {
        try MappedPCMSampleSource(
            url: CaptureSessionPaths.pcmURL(sessionDirectory: try sessionDirectory(fixture: fixture), source: .mic))
    }

    func testDualPairsSpeechPhrasesWithDictationPhrases() async throws {
        try await skipUnlessSpeechUsable()

        let items = try await DualBatchRecognizer.transcribe(
            source: try source(fixture: "plain"), locale: locale, glossary: Glossary(), mode: .dual, progress: { _ in })

        XCTAssertFalse(items.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.candidates.first?.engine == .speech })
        XCTAssertTrue(items.contains { $0.candidates.contains { $0.engine == .dictation } }, "\(items)")
        XCTAssertTrue(items.map { $0.candidates[0].text }.joined().contains("散歩"), "\(items)")
    }

    func testSingleModeHasNoDictationCandidates() async throws {
        try await skipUnlessSpeechUsable()

        let items = try await DualBatchRecognizer.transcribe(
            source: try source(fixture: "plain"), locale: locale, glossary: Glossary(), mode: .single, progress: { _ in })

        XCTAssertFalse(items.isEmpty)
        XCTAssertTrue(items.allSatisfy { $0.candidates.count == 1 })
    }

    func testSilenceFinishesWithoutHanging() async throws {
        try await skipUnlessSpeechUsable()
        let started = Date()

        let items = try await DualBatchRecognizer.transcribe(
            source: try source(fixture: "silence"), locale: locale, glossary: Glossary(), mode: .dual, progress: { _ in })

        XCTAssertLessThan(Date().timeIntervalSince(started), 60)
        XCTAssertTrue(items.allSatisfy { $0.candidates[0].text.count <= 1 }, "\(items)")
    }

    /// 本物のSpeechとFluidAudioで、一段目が発話と候補を1対1で出す
    func testFinalizeRunnerWithTheSystemEnginesProducesUtterancesAndMatchingCandidates() async throws {
        try await skipUnlessSpeechUsable()
        let directory = try sessionDirectory(fixture: "plain")
        let engines = try await FinalizeEngines.system(locale: locale, glossary: Glossary(), mode: .dual)

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: nil, engines: engines, progress: { _, _, _ in })

        let utterances = output.result.sources.flatMap(\.utterances)
        XCTAssertFalse(utterances.isEmpty)
        XCTAssertEqual(output.candidates.map(\.utterance), utterances.map(\.id))
        XCTAssertTrue(utterances.contains { $0.text.contains("散歩") }, "\(utterances.map(\.text))")
    }

    func testFinalizeRunnerOnSilenceEndsWithoutUtterances() async throws {
        try await skipUnlessSpeechUsable()
        let directory = try sessionDirectory(fixture: "silence")
        let engines = try await FinalizeEngines.system(locale: locale, glossary: Glossary(), mode: .dual)

        let output = try await FinalizeRunner.run(
            sessionDirectory: directory, run: 1, speakers: nil, engines: engines, progress: { _, _, _ in })

        XCTAssertTrue(output.result.sources.flatMap(\.utterances).allSatisfy { $0.text.count <= 1 })
    }
}
#endif
