import Foundation

/// 音を拾った入力機材。Macでは内蔵マイクかAirPodsか等が収録ごとに変わる
public struct InputDevice: Codable, Sendable, Equatable {
    public var name: String      // AVCaptureDevice.localizedName
    public var uid: String       // AVCaptureDevice.uniqueID
    public var spatial: Bool     // 開始時の isMultichannelAudioModeSupported(.firstOrderAmbisonics)

    public init(name: String, uid: String, spatial: Bool) {
        self.name = name
        self.uid = uid
        self.spatial = spatial
    }

    /// Macのシステム音声tap
    public static let system = InputDevice(name: "system", uid: "system", spatial: false)
}
