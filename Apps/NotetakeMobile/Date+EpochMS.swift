import Foundation

extension Date {
    /// UNIX epochからのミリ秒
    var epochMS: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
