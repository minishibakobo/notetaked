import FluidAudio
import Foundation
import NotetakeCore
import NotetakeEngine
import XCTest

@testable import notetaked

/// 合成音声の会話fixture（`scripts/make-eval-fixtures.sh`）で、既定の話者分離の人数とDERを確かめる。
/// fixtureは`NotetakeEngineTests`のもの（iOSシミュレーターの速度の確認と共有するので、複製しない）を`#filePath`相対で読む。
/// 話者のmodelは初回に取得するので、取得できない環境（offline）ではskipする。
/// 値は`docs/eval/2026-12-11-diarization.md`の計測（Mac）。合成音声での値で、人の声での値ではない
final class DiarizationEvalTests: XCTestCase {
    private struct Recorded {
        var fixture: String
        var speakers: Int
        /// 計測した既定のDER
        var der: Double
    }

    /// 既定（人数の指定なし）で人数が合う6本。調整に使った4本と、1人だけの2本
    private static let matched: [Recorded] = [
        Recorded(fixture: "conv-2-alternate", speakers: 2, der: 0.0000),
        Recorded(fixture: "conv-2-long", speakers: 2, der: 0.0821),
        Recorded(fixture: "conv-3-backchannel", speakers: 3, der: 0.0876),
        Recorded(fixture: "conv-4-meeting", speakers: 4, der: 0.2578),
        Recorded(fixture: "mono-long", speakers: 1, der: 0.0040),
        Recorded(fixture: "mono-varied", speakers: 1, der: 0.0000),
    ]
    /// 調整に使わなかった検証用の1本。既定では3人を2人にまとめる（過統合が残っている。docの「採った既定」）
    private static let holdout = Recorded(fixture: "conv-3-holdout", speakers: 3, der: 0.2056)
    /// 人数を指定した経路（確定し直し）で、全7本の人数が合う。値はその時のDER
    private static let given: [Recorded] =
        matched.map { Recorded(fixture: $0.fixture, speakers: $0.speakers, der: $0.fixture == "conv-4-meeting" ? 0.1577 : $0.der) }
        + [Recorded(fixture: "conv-3-holdout", speakers: 3, der: 0.0430)]

    /// 計算の揺れ（Neural Engine / CPU、OSの版）に対する余裕
    private static let margin = 0.03

    private func fixtureURL(_ name: String, _ ext: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("NotetakeEngineTests/Fixtures/eval/\(name).\(ext)")
    }

    private func reference(_ name: String) throws -> [SpeakerTurn] {
        RTTM.parse(try String(contentsOf: fixtureURL(name, "rttm"), encoding: .utf8))
    }

    /// modelを取得できない環境ではtestをskipする
    private func evaluate(_ variant: DiarizationVariant, _ name: String) async throws -> DiarizationEval.Result {
        do {
            return try await DiarizationEval.evaluate(
                variant: variant, wav: fixtureURL(name, "wav"), reference: try reference(name))
        } catch let error as DownloadError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        } catch let error as URLError {
            throw XCTSkip("話者分離のmodelを取得できない環境: \(error)")
        }
    }

    func testDefaultFindsTheSpeakerCountAndStaysWithinRecordedDER() async throws {
        for recorded in Self.matched {
            let result = try await evaluate(DiarizationEval.current, recorded.fixture)

            XCTAssertEqual(result.score.estimatedSpeakers, recorded.speakers, recorded.fixture)
            XCTAssertLessThanOrEqual(result.score.der, recorded.der + Self.margin, recorded.fixture)
        }
    }

    /// 1人だけの会話は、声の調子や話速が揺れても1人のまま（過分割しない）
    func testSingleSpeakerFixturesStayOneSpeaker() async throws {
        for name in ["mono-long", "mono-varied"] {
            let result = try await evaluate(DiarizationEval.current, name)

            XCTAssertEqual(result.score.estimatedSpeakers, 1, name)
        }
    }

    func testHoldoutStaysWithinRecordedDER() async throws {
        let result = try await evaluate(DiarizationEval.current, Self.holdout.fixture)

        XCTAssertLessThanOrEqual(result.score.der, Self.holdout.der + Self.margin)
    }

    /// 確定し直しの人数指定でも同じ方式が使われ、指定した人数になる。距離だけは人数指定用の値（高い距離は指定した人数に届かない）
    func testGivingTheSpeakerCountReachesTheCountOnEveryFixture() async throws {
        var given = DiarizationEval.current
        given.givesSpeakerCount = true
        for recorded in Self.given {
            let result = try await evaluate(given, recorded.fixture)

            XCTAssertEqual(result.score.estimatedSpeakers, recorded.speakers, recorded.fixture)
            XCTAssertLessThanOrEqual(result.score.der, recorded.der + Self.margin, recorded.fixture)
        }
    }

    /// 改修前の既定は、人数を取り違える（過統合・過分割）fixtureが多い。既定は人数が合う数が増える
    func testDefaultMatchesMoreSpeakerCountsThanTheBaseline() async throws {
        var baselineMatches = 0
        var currentMatches = 0
        for name in (Self.matched + [Self.holdout]).map(\.fixture) {
            let baseline = try await evaluate(DiarizationEval.baseline, name)
            let current = try await evaluate(DiarizationEval.current, name)
            baselineMatches += baseline.score.estimatedSpeakers == baseline.score.referenceSpeakers ? 1 : 0
            currentMatches += current.score.estimatedSpeakers == current.score.referenceSpeakers ? 1 : 0
        }

        XCTAssertEqual(baselineMatches, 3)
        XCTAssertEqual(currentMatches, 6)
    }
}
