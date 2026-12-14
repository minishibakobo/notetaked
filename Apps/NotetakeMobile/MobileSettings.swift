import Foundation
import UIKit

/// iPhone appの設定値。名前・deviceIDをUserDefaultsへ永続化する。
@MainActor
@Observable
final class MobileSettings {
    private enum DefaultsKey {
        static let ownerName = "ownerName"
        static let deviceID = "deviceID"
    }

    /// 自分の名前（Segmentの`owner`に使う）。既定"私"
    var ownerName: String {
        didSet { UserDefaults.standard.set(ownerName, forKey: DefaultsKey.ownerName) }
    }

    /// このデバイスの永続id（UUID、初回生成しUserDefaultsに保存）
    let deviceID: String

    /// `UIDevice.current.name`
    let deviceName: String

    init() {
        let defaults = UserDefaults.standard
        ownerName = defaults.string(forKey: DefaultsKey.ownerName) ?? "私"

        if let existing = defaults.string(forKey: DefaultsKey.deviceID), !existing.isEmpty {
            deviceID = existing
        } else {
            let generated = UUID().uuidString
            defaults.set(generated, forKey: DefaultsKey.deviceID)
            deviceID = generated
        }

        deviceName = UIDevice.current.name
    }
}
