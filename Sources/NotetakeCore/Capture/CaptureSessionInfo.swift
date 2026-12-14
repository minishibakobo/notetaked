import Foundation

/// 生音声ディレクトリの`session.json`。serveが収録の開始時に書き、確定処理が出力先とMacの情報を知るために読む
public struct CaptureSessionInfo: Codable, Equatable, Sendable {
    public var outputDirectory: String
    public var device: String
    public var deviceName: String
    public var owner: String
    /// 収録した端末の種類。確定した議事録の場所ラベルの機材名になる。旧形式（keyが無い）はMac
    public var platform: Platform

    enum CodingKeys: String, CodingKey {
        case outputDirectory = "output_directory"
        case device
        case deviceName = "device_name"
        case owner
        case platform
    }

    public init(
        outputDirectory: String, device: String, deviceName: String, owner: String, platform: Platform = .mac
    ) {
        self.outputDirectory = outputDirectory
        self.device = device
        self.deviceName = deviceName
        self.owner = owner
        self.platform = platform
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        outputDirectory = try container.decode(String.self, forKey: .outputDirectory)
        device = try container.decode(String.self, forKey: .device)
        deviceName = try container.decode(String.self, forKey: .deviceName)
        owner = try container.decode(String.self, forKey: .owner)
        platform = try container.decodeIfPresent(Platform.self, forKey: .platform) ?? .mac
    }
}
