import Foundation

/// capture-daemonが望む状態のファイルを見張る。更新時刻が変わった時だけ読み直す
public struct DesiredStateWatcher: Sendable {
    public enum Change: Equatable, Sendable {
        case changed(CaptureDesiredState)
        /// 中身を解釈できない。capture-daemonは今の取り込みを変えずに続ける
        case unreadable(String)
    }

    private let url: URL
    private var checked = false
    private var lastModified: Date?
    private var lastStatFailure: String?

    public init(url: URL) {
        self.url = url
    }

    /// 最初の呼び出しと、前回から更新時刻が変わった時だけ値を返す。ファイルが無いのは停止中として扱う。
    /// 更新時刻を取れない他の失敗は停止とせず、`unreadable`として同じ失敗を1度だけ返す
    public mutating func poll() -> Change? {
        let modified: Date?
        do {
            modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            lastStatFailure = nil
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            modified = nil
            lastStatFailure = nil
        } catch {
            // 説明文には毎回変わる値が入るため、同じ失敗かどうかはdomainとcodeで見分ける
            let kind = "\((error as NSError).domain) \((error as NSError).code)"
            guard kind != lastStatFailure else { return nil }
            lastStatFailure = kind
            return .unreadable("\(error)")
        }
        if checked, modified == lastModified {
            return nil
        }
        checked = true
        lastModified = modified
        guard modified != nil else {
            return .changed(.stopped)
        }
        do {
            return .changed(try JSONFile.read(CaptureDesiredState.self, from: url) ?? .stopped)
        } catch {
            return .unreadable("\(error)")
        }
    }
}
