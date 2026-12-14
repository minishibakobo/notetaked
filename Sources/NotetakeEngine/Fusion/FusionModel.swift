import Foundation
import NotetakeCore

/// 2系統の候補を1文に合成するmodel。本物は`FoundationModelFuser`、テストは偽物。
public protocol FusionModel: Sendable {
    func fuse(_ request: FusionRequest) async throws -> FusionReply
}
