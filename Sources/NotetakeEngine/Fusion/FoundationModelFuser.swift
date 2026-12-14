import Foundation
import NotetakeCore

#if canImport(FoundationModels)
import FoundationModels
#endif

#if canImport(FoundationModels)
/// 端末上のFoundation Modelsで合成する。`SystemLanguageModel`だけを使い、`PrivateCloudComputeLanguageModel`は
/// 端末の外へ出るので使わない。guardrailsは`.permissiveContentTransformations`
/// （既定だと、ふつうの文字起こしが`May contain unsafe content`で断られる。spike節5）。
@available(macOS 26, iOS 26, *)
public struct FoundationModelFuser: FusionModel {
    @Generable
    // @Generableのマクロが作る拡張からprivateは見えないので、module内部に留める
    struct GeneratedReply {
        @Guide(description: "候補から選んで整えた1文。前置き（「候補A:」など）や説明は書かない")
        var text: String
        @Guide(description: "土台にした候補。Speechの候補ならspeech、Dictationならdictation、両方を使ったならmixed")
        var basis: GeneratedBasis
    }

    @Generable
    enum GeneratedBasis {
        case speech
        case dictation
        case mixed
    }

    // 例には用語集の語を書かない（spikeで、例にあった語を無関係な場所へ差し込んだ）
    private static let instructions = """
        会議の音声認識の確定を1文に整える。候補の中から最も正しい読みを選び、句読点と表記だけを整える。\
        候補に無い語を足さない。要約しない。用語集の語に音が近い候補は用語集の表記にする。\
        直前の発話は文脈の参考で、出力に含めない。
        """

    private let model: SystemLanguageModel

    /// 整形（`Polisher`）が同じ`SystemLanguageModel`・guardrailsで`LanguageModelSession`を作るための口
    var languageModel: SystemLanguageModel { model }

    private init(model: SystemLanguageModel) {
        self.model = model
    }

    /// Apple Intelligenceが使えなければnil。作った時に1度prewarmする（最初のrespondが数秒かかるため）
    public static func makeIfAvailable() -> FusionModel? {
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        guard case .available = model.availability else { return nil }
        LanguageModelSession(model: model, instructions: instructions).prewarm()
        return FoundationModelFuser(model: model)
    }

    /// 利用できない理由（`makeIfAvailable()`がnilの時の説明用。使えるならnil）
    public static func unavailabilityReason() -> String? {
        let model = SystemLanguageModel(guardrails: .permissiveContentTransformations)
        switch model.availability {
        case .available: return nil
        case .unavailable(let reason): return String(describing: reason)
        }
    }

    public func fuse(_ request: FusionRequest) async throws -> FusionReply {
        // 4096 tokenの制約があるので、sessionは要求ごとに作り、履歴を持ち越さない
        let session = LanguageModelSession(model: model, instructions: Self.instructions)
        let response = try await session.respond(to: Self.prompt(for: request), generating: GeneratedReply.self)
        let basis: FusionReply.Basis =
            switch response.content.basis {
            case .speech: .speech
            case .dictation: .dictation
            case .mixed: .mixed
            }
        return FusionReply(text: response.content.text, basis: basis)
    }

    static func prompt(for request: FusionRequest) -> String {
        var lines: [String] = []
        if !request.glossary.isEmpty {
            lines.append("## 用語集")
            lines.append(request.glossary.joined(separator: "、"))
        }
        if !request.context.isEmpty {
            lines.append("## 直前の発話（出力しない）")
            lines.append(contentsOf: request.context)
        }
        lines.append("## 候補")
        lines.append(Self.line(label: "Speech", request.primary))
        for secondary in request.secondaries {
            lines.append(Self.line(label: secondary.engine == .speech ? "Speech" : "Dictation", secondary))
        }
        return lines.joined(separator: "\n")
    }

    private static func line(label: String, _ candidate: FusionCandidate) -> String {
        var line = "\(label): \(candidate.text)"
        if !candidate.alternatives.isEmpty {
            line += "（他の読み: \(candidate.alternatives.joined(separator: " / "))）"
        }
        return line
    }
}

@available(macOS 26, iOS 26, *)
extension FusionService {
    /// 合成と同じ`SystemLanguageModel`。端末で1つにして整形がmodelを分けないための口。
    /// 使えない間と、`FoundationModelFuser`以外のmodel（テストの偽物）の時はnil
    func systemLanguageModel() async -> SystemLanguageModel? {
        (await currentModel() as? FoundationModelFuser)?.languageModel
    }
}
#endif
