import Foundation

extension Date {
    /// epochからのms（四捨五入）
    var epochMS: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
