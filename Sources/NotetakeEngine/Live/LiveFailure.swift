import Foundation
import NotetakeCore

public struct LiveFailure: Sendable, Equatable {
    public var operation: LiveOperation
    /// 利用者へ見せる文。発話の本文は入れない
    public var message: String

    public init(operation: LiveOperation, message: String) {
        self.operation = operation
        self.message = message
    }
}
