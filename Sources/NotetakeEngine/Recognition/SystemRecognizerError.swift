#if canImport(Speech)
import AVFoundation
import CoreMedia
import Foundation
import NotetakeCore
import Speech

public enum SystemRecognizerError: Error, Equatable {
    case unsupportedLocale(Locale)
    case noCompatibleAudioFormat
    /// 一括認識は、生音声と認識の入力のsample rateが同じ前提
    case unsupportedSampleRate(Double)
}
#endif
