import Foundation
import XCTest

/// simulatorで動かせないテストを飛ばす。`#if targetEnvironment(simulator)`の直下にthrowや定数を置くと後続が「実行されない」警告になりbuild警告ゼロのgateに落ちるため、実行時の環境変数で判定する
func skipOnSimulator(_ reason: String) throws {
    if ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] != nil {
        throw XCTSkip(reason)
    }
}
