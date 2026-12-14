import Foundation
import NotetakeCore

/// メニューバーappの設定の`UserDefaults`への保存と読み出し。読む時の正規化（固定先のUID・自動区切りの間隔）もここで行う。
/// 設定の変更を何へ反映するか（daemonの再起動・マイクのモニター・区切りのタイマー）は`AppModel`が決める
struct AppSettingsStore {
    private enum Key {
        static let outputDirectory = "outputDirectory"
        static let ownerName = "ownerName"
        static let rotationIntervalHours = "rotationIntervalHours"
        static let preferredInputDeviceUID = "preferredInputDeviceUID"
    }

    struct Loaded {
        var outputDirectory: URL?
        var ownerName: String
        var preferredInputDeviceUID: String?
        var rotationIntervalHours: Double
    }

    private let defaults = UserDefaults.standard

    func load() -> Loaded {
        let outputDirectory: URL?
        if let path = defaults.string(forKey: Key.outputDirectory), !path.isEmpty {
            outputDirectory = URL(fileURLWithPath: path)
        } else {
            outputDirectory = nil
        }
        let storedUID = defaults.string(forKey: Key.preferredInputDeviceUID).flatMap { $0.isEmpty ? nil : $0 }
        // iPhone連携のマイク（Continuity）を保存していた場合はnil（内蔵マイク）へ戻す。変わった時は保存も更新する
        let sanitizedUID = InputDeviceResolution.sanitizedPreferredUID(storedUID, candidates: InputDeviceProbe.candidates())
        if sanitizedUID != storedUID { save(preferredInputDeviceUID: sanitizedUID) }
        let hours: Double
        if defaults.object(forKey: Key.rotationIntervalHours) == nil {
            hours = RotationSchedule.defaultIntervalHours
        } else {
            hours = RotationSchedule.normalizedIntervalHours(defaults.double(forKey: Key.rotationIntervalHours))
        }
        return Loaded(
            outputDirectory: outputDirectory,
            ownerName: defaults.string(forKey: Key.ownerName) ?? "私",
            preferredInputDeviceUID: sanitizedUID,
            rotationIntervalHours: hours)
    }

    func save(outputDirectory: URL?) {
        if let outputDirectory {
            defaults.set(outputDirectory.path, forKey: Key.outputDirectory)
        } else {
            defaults.removeObject(forKey: Key.outputDirectory)
        }
    }

    func save(ownerName: String) {
        defaults.set(ownerName, forKey: Key.ownerName)
    }

    func save(preferredInputDeviceUID: String?) {
        if let preferredInputDeviceUID {
            defaults.set(preferredInputDeviceUID, forKey: Key.preferredInputDeviceUID)
        } else {
            defaults.removeObject(forKey: Key.preferredInputDeviceUID)
        }
    }

    func save(rotationIntervalHours: Double) {
        defaults.set(rotationIntervalHours, forKey: Key.rotationIntervalHours)
    }
}
