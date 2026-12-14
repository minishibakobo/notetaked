import Foundation
import NotetakeCore

public enum FusionOutcome: Sendable, Equatable {
    case fused(text: String, basis: FusionReply.Basis)
    case kept(reason: KeptReason)
}
