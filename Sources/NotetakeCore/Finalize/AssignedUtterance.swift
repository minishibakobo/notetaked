import Foundation

public struct AssignedUtterance: Equatable, Sendable {
    public var speaker: String?
    public var text: String
    public var startMS: Int64
    public var endMS: Int64
    public var confidence: Double?
}
