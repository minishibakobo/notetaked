import Foundation

/// 生音声を残す期間。一段目が済んだ生音声は、すぐ消さずにこの日数を過ぎてから消す
/// （消すまでの間は、人数を指定した確定し直しができる）
public enum RawAudioRetention {
    public static let days = 7
}
