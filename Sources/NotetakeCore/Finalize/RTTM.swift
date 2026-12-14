import Foundation

/// 話者分離の正解を書くRTTM（Rich Transcription Time Marked）の読み
public enum RTTM {
    /// RTTMの`SPEAKER <file> <ch> <start> <dur> <NA> <NA> <speaker> <NA> <NA>`行。他の行は読まない
    public static func parse(_ text: String) -> [SpeakerTurn] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 8, fields[0] == "SPEAKER", let start = Double(fields[3]), let duration = Double(fields[4])
            else { return nil }
            return SpeakerTurn(
                speaker: String(fields[7]), startMS: Int64((start * 1000).rounded()),
                endMS: Int64(((start + duration) * 1000).rounded()))
        }
    }
}
