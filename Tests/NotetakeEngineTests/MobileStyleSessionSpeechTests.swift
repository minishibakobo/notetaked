#if canImport(Speech)
import AVFoundation
import NotetakeCore
import Speech
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// iPhoneと同じ組み立てを、実際のSpeechとfixtureの音声で回す。Speechが使えない環境（iOSシミュレーター）ではskipする。
/// 偽の認識で同じ流れを確かめるのは`MobileStyleSessionTests`
final class MobileStyleSessionSpeechTests: XCTestCase {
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

    private func fixtureSamples(_ name: String) throws -> [Float] {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleToken.self)
        #endif
        let url = try XCTUnwrap(bundle.url(forResource: name, withExtension: "wav", subdirectory: "Fixtures/eval"))
        let file = try AVAudioFile(forReading: url)
        let converter = try AudioConverter(from: file.processingFormat, to: PCMBuffer.captureFormat())
        let input = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        let converted = try converter.convert(input)
        return Array(UnsafeBufferPointer(start: converted.floatChannelData?[0], count: Int(converted.frameLength)))
    }

    func testARealRecognitionOfAFixtureLandsInRawAudioLiveTextAndTimedRecords() async throws {
        try await skipUnlessSpeechUsable()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("mobile-speech-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let samples = try fixtureSamples("plain")
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: Glossary(), mode: .dual, precise: false)
        let prefix = "2026-12-11_153045-iphone"
        let pipeline = try makeSingleLaneSession(
            prefix: prefix, outputDirectory: root.appendingPathComponent("Documents"),
            captureDirectory: root.appendingPathComponent("capture/\(prefix)"), deviceID: "d", deviceName: "n",
            input: InputDevice(name: "iPhone", uid: "u", spatial: false), transcriber: transcriber,
            fusion: FusionService(model: { FakeFusionModel.echo() }))
        try await pipeline.begin()

        let startMS: Int64 = 1_800_000_000_000
        let chunk = 1_600
        var offset = 0
        while offset < samples.count {
            let slice = Array(samples[offset..<min(offset + chunk, samples.count)])
            await pipeline.feed(samples: slice, bufferStartMS: startMS + Int64(offset) * 1000 / 16_000)
            offset += chunk
        }
        await pipeline.stop()
        await pipeline.settled()

        let documents = root.appendingPathComponent("Documents")
        let live = try String(contentsOf: documents.appendingPathComponent("\(prefix).live.txt"), encoding: .utf8)
        XCTAssertFalse(live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        let records = SessionTranscript.records(
            timedText: try String(contentsOf: documents.appendingPathComponent("\(prefix).timed.jsonl"), encoding: .utf8))
        let segments = records.compactMap { if case .segment(let s) = $0 { s } else { nil } }
        XCTAssertFalse(segments.isEmpty)
        XCTAssertTrue(segments.allSatisfy { $0.start >= startMS && $0.end <= startMS + 1_000 * Int64(samples.count / 16_000 + 2) })
        let pcm = try Data(contentsOf: root.appendingPathComponent("capture/\(prefix)/mic.pcm"))
        XCTAssertEqual(CapturePCM.decode(pcm).count, samples.count)
    }
}
#endif
