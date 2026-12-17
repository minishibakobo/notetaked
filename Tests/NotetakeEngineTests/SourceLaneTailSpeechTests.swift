#if canImport(Speech)
import AVFoundation
import NotetakeCore
import Speech
import XCTest

@testable import NotetakeEngine

private final class BundleToken {}

/// capture-daemonが書いたファイルを読む入力（`.tail`）を、実際のSpeechとfixtureの音声で回す。
/// Speechが使えない環境（iOSシミュレーター）ではskipする。偽の認識で同じ流れを確かめるのは`SourceLaneTailTests`
final class SourceLaneTailSpeechTests: XCTestCase {
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [SourceLane.Event] = []

        func append(_ event: SourceLane.Event) { lock.withLock { events.append(event) } }

        var pieces: [SourceLane.Piece] {
            lock.withLock { events.compactMap { if case .l1(let p) = $0 { p } else { nil } } }
        }

        var candidates: [(id: UUID, primary: FusionCandidate, secondaries: [FusionCandidate])] {
            lock.withLock {
                events.compactMap {
                    if case .candidatesReady(let id, let primary, let secondaries) = $0 { (id, primary, secondaries) } else { nil }
                }
            }
        }

        var failures: [LiveFailure] {
            lock.withLock { events.compactMap { if case .failure(let f) = $0 { f } else { nil } } }
        }
    }

    private let locale = Locale(identifier: "ja-JP")
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("lane-tail-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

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

    private func makeLane(source: Source, inputDevice: InputDevice) async throws -> (lane: SourceLane, pcmURL: URL) {
        let pcmURL = CaptureSessionPaths.pcmURL(sessionDirectory: directory, source: source)
        let transcriber = try await DualLiveRecognizer(locale: locale, glossary: Glossary(), mode: .dual, precise: false)
        let lane = try SourceLane(
            configuration: .init(
                source: source, captureDirectory: directory, inputDevice: inputDevice,
                inputMode: .tail(
                    pcmURL: pcmURL, metaURL: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: source),
                    startAtEnd: false)),
            transcriber: transcriber)
        return (lane, pcmURL)
    }

    private func appendSilence(to url: URL, samples: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: CapturePCM.encode([Float](repeating: 0, count: samples)))
    }

    func testARealRecognitionOfTheDaemonsFileGivesWallClockTimesToThePieceAndItsFusionCandidate() async throws {
        try await skipUnlessSpeechUsable()
        let (lane, pcmURL) = try await makeLane(source: .system, inputDevice: .system)
        let speech = try fixtureSamples("plain")
        try CapturePCM.encode([Float](repeating: 0, count: 16_000) + speech).write(to: pcmURL)
        let anchorMS: Int64 = 1_800_000_000_000
        let anchor = try CaptureMetaLine.anchor(CaptureAnchor(sample: 0, ms: anchorMS)).encodedLine()
        try Data((anchor + "\n").utf8).write(to: CaptureSessionPaths.metaURL(sessionDirectory: directory, source: .system))

        let collector = Collector()
        try await lane.open()
        try await lane.start { collector.append($0) }
        // 収録中と同じように無音を書き足し続けると、文字起こしが発話を確定させる
        let deadline = Date().addingTimeInterval(40)
        while collector.pieces.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(200))
            try appendSilence(to: pcmURL, samples: 3_200)
        }
        await lane.stop()

        let piece = try XCTUnwrap(collector.pieces.first)
        XCTAssertGreaterThanOrEqual(piece.startMS, anchorMS + 500)
        XCTAssertGreaterThan(piece.endMS, piece.startMS)
        XCTAssertEqual(piece.input, .system)
        XCTAssertGreaterThan(piece.levelDBFS, -60)
        // 確定（L1）には、同じidの合成の入力が1つ付く。その時刻も壁時計（確定のsegと同じ基準）
        let candidates = collector.candidates.filter { $0.id == piece.id }
        XCTAssertEqual(candidates.count, 1)
        let primary = try XCTUnwrap(candidates.first?.primary)
        XCTAssertEqual(primary.text, piece.text)
        XCTAssertEqual(primary.startMS, piece.startMS)
        XCTAssertEqual(primary.endMS, piece.endMS)
        XCTAssertTrue(candidates.first?.secondaries.allSatisfy { $0.startMS >= anchorMS } ?? true)
    }

    func testARealRecognitionStoppedBeforeAnyAudioArrivesReportsNoFailure() async throws {
        try await skipUnlessSpeechUsable()
        let (lane, _) = try await makeLane(
            source: .mic, inputDevice: InputDevice(name: "マイク", uid: "mic", spatial: false))
        let collector = Collector()
        try await lane.open()
        try await lane.start { collector.append($0) }
        try await Task.sleep(for: .milliseconds(300))
        await lane.stop()

        XCTAssertTrue(collector.failures.isEmpty)
    }
}
#endif
