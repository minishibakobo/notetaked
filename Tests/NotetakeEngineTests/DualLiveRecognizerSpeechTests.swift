#if canImport(Speech)
import AVFoundation
import NotetakeCore
import Speech
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// fixtureの音声を実際のSpeechへ流す。Speechが使えない環境（iOSシミュレーター）ではskipする
final class DualLiveRecognizerSpeechTests: XCTestCase {
    private let locale = Locale(identifier: "ja-JP")

    private func skipUnlessSpeechUsable() async throws {
        let speech = SystemLiveRecognizer.makeTranscriber(locale: locale)
        let dictation = SystemLiveRecognizer.makeDictationTranscriber(locale: locale)
        let target = locale.identifier(.bcp47)
        let speechInstalled = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == target }
        let dictationInstalled = await DictationTranscriber.installedLocales.contains { $0.identifier(.bcp47) == target }
        let installed = speechInstalled && dictationInstalled
        let speechFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [speech])
        let dictationFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [dictation])
        try XCTSkipUnless(
            SpeechTranscriber.isAvailable && installed && speechFormat != nil && dictationFormat != nil,
            "Speechが使えない環境（iOSシミュレーターなど）")
    }

    private func fixtureURL(_ name: String) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleToken.self)
        #endif
        return try XCTUnwrap(
            bundle.url(forResource: name, withExtension: "wav", subdirectory: "Fixtures/eval"))
    }

    /// fixtureを100msずつ、待たずに流す（実時間より速い）
    private func feedFixture(_ name: String, to transcriber: DualLiveRecognizer) async throws {
        let file = try AVAudioFile(forReading: try fixtureURL(name))
        let converter = try AudioConverter(from: file.processingFormat, to: transcriber.inputFormat)
        let chunkFrames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        var sampleTime: AVAudioFramePosition = 0
        while file.framePosition < file.length {
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames))
            try file.read(into: input, frameCount: chunkFrames)
            let converted = try converter.convert(input)
            let frames = AVAudioFramePosition(converted.frameLength)
            await transcriber.feed(converted, at: sampleTime)
            sampleTime += frames
        }
    }

    private func run(fixture: String, mode: DualLiveRecognizer.Mode) async throws -> (OutputCollector, TimeInterval) {
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: Glossary(), mode: mode, precise: false)
        let collector = OutputCollector()
        let stream = try await transcriber.start()
        let consumer = Task { await collector.run(stream) }
        try await feedFixture(fixture, to: transcriber)
        let started = Date()
        try await transcriber.finish()
        let finishSeconds = Date().timeIntervalSince(started)
        await consumer.value
        return (collector, finishSeconds)
    }

    func testDualProducesVolatilePrimaryAndOneReadyPerPrimary() async throws {
        try await skipUnlessSpeechUsable()

        let (collector, _) = try await run(fixture: "plain", mode: .dual)

        let volatile = await collector.volatileTexts
        let primaries = await collector.primaryCount
        let readies = await collector.readies
        let outputs = await collector.outputs
        XCTAssertGreaterThanOrEqual(volatile.count, 1)
        XCTAssertGreaterThanOrEqual(primaries, 1)
        XCTAssertEqual(readies.count, primaries, "primaryごとにcandidatesReadyがちょうど1回: \(outputs)")
        XCTAssertTrue(readies.contains { !$0.secondaries.isEmpty }, "Dの結果が組になる: \(outputs)")
    }

    func testSingleModeHasNoSecondaries() async throws {
        try await skipUnlessSpeechUsable()

        let (collector, _) = try await run(fixture: "plain", mode: .single)

        let primaries = await collector.primaryCount
        let readies = await collector.readies
        XCTAssertGreaterThanOrEqual(primaries, 1)
        XCTAssertEqual(readies.count, primaries)
        XCTAssertTrue(readies.allSatisfy { $0.secondaries.isEmpty })
    }

    /// 無音でSが「あ」を1つ出す幻聴は`.fastResults`でも残る（spike）。ここで確かめるのは、
    /// 無音で終わりが詰まらないことと、Dが何も足さないこと。幻聴の除去は合成の作りすぎ検査の役目
    func testSilenceFinishesWithinFiveSecondsAndDictationAddsNothing() async throws {
        try await skipUnlessSpeechUsable()

        let (collector, finishSeconds) = try await run(fixture: "silence", mode: .dual)

        let outputs = await collector.outputs
        let volatile = await collector.volatileTexts
        let readies = await collector.readies
        XCTAssertLessThan(finishSeconds, 5.5)
        XCTAssertTrue(volatile.allSatisfy { $0.count <= 1 }, "\(outputs)")
        XCTAssertTrue(readies.allSatisfy { $0.primary.text.count <= 1 && $0.secondaries.isEmpty }, "\(outputs)")
    }
}
#endif
