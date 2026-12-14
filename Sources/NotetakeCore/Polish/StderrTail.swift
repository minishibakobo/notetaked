import Foundation

/// 子processのstderrから、失敗の理由として画面へ出す末尾の1行を取り出す
public enum StderrTail {
    /// 空行を除いた最後の行。何も無ければ空文字
    public static func lastLine(of text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    }

    public static func lastLine(of data: Data) -> String {
        lastLine(of: String(data: data, encoding: .utf8) ?? "")
    }
}
