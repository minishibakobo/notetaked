import NotetakeCore
import XCTest

@testable import NotetakeEngine

#if canImport(FoundationModels)

/// 端末上のLLMを実際に呼ぶ。出力は実行ごとに変わるので、値でなく「壊れ方をしない」ことだけを確かめる
final class FoundationModelFuserTests: XCTestCase {
    func testPromptHasGlossaryContextAndEveryCandidateWithoutLabelsThatCouldLeakIntoOutput() {
        let request = FusionRequest(
            primary: FusionCandidate(engine: .speech, text: "今日は晴れです", alternatives: ["今日は晴れだ"], startMS: 0, endMS: 1_000),
            secondaries: [FusionCandidate(engine: .dictation, text: "きょうは晴れです", startMS: 0, endMS: 1_000)],
            context: ["前の発話です"], glossary: ["notetaked"])

        let prompt = FoundationModelFuser.prompt(for: request)

        for expected in ["notetaked", "前の発話です", "今日は晴れです", "今日は晴れだ", "きょうは晴れです"] {
            XCTAssertTrue(prompt.contains(expected), expected)
        }
        XCTAssertFalse(prompt.contains("候補A"))
    }

    func testRealModelFusesOrIsRejectedButNeitherFailsNorIsUnavailable() async throws {
        try skipOnSimulator("simulatorではFoundationModelsの推論が許されない。macOSのswift testで確かめる")
        guard let model = FoundationModelFuser.makeIfAvailable() else {
            throw XCTSkip("Apple Intelligenceが使えない: \(FoundationModelFuser.unavailabilityReason() ?? "理由不明")")
        }
        let worker = FusionWorker(model: model)
        let collected = Task {
            var outcomes: [FusionOutcome] = []
            for await item in worker.outcomes { outcomes.append(item.outcome) }
            return outcomes
        }
        let request = FusionRequest(
            primary: FusionCandidate(engine: .speech, text: "えっと今日は晴れですね", startMS: 0, endMS: 3_000),
            secondaries: [FusionCandidate(engine: .dictation, text: "えっと、今日は晴れですね", startMS: 0, endMS: 3_000)],
            glossary: ["Swift"])

        await worker.submit(id: UUID(), request: request, priority: .mic)
        await worker.finish()

        let outcomes = await collected.value
        XCTAssertEqual(outcomes.count, 1)
        switch outcomes.first {
        case .fused(let text, _):
            XCTAssertFalse(text.isEmpty)
            XCTAssertNil(
                text.range(
                    of: #"^\s*(候補|出力|回答|結果|Speech|Dictation|[AB])[A-Za-z]?\s*[:：]"#, options: .regularExpression),
                "「候補A:」「A:」「出力:」などの前置きが先頭に付かない: \(text)")
            XCTAssertFalse(text.hasPrefix("候補"), "前置きが混ざらない: \(text)")
        case .kept(.rejected):
            break
        default:
            XCTFail("fusedかrejectedのはず: \(String(describing: outcomes.first))")
        }
    }
}

#endif
