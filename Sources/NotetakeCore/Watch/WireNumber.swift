import Foundation

enum WireNumber {
    /// Int / Int64 / NSNumber / 整数値のDoubleを許す。boolと小数は読まない
    static func int64(_ any: Any?) -> Int64? {
        if let number = any as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        switch any {
        case let v as Int64: return v
        case let v as Int: return Int64(v)
        case let v as Double: return Int64(exactly: v)
        case let v as NSNumber: return Int64(exactly: v.doubleValue)
        default: return nil
        }
    }
}
