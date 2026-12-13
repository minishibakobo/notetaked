import Foundation
import NotetakeCore
import ServiceManagement

/// 原因ごとのエラーの集まりと、その期限切れ・`retrying`の昇格・ログイン項目の確認。
/// 出し入れの規則はNotetakeCoreの`AppErrorRules`に置き、ここでは失敗・成功の地点で`AppErrorKey`のkeyを
/// `set` / `resolve`するだけにする。メニューバーのアイコンはパネルが閉じていても戻るので、予約はappが持つ
@MainActor
@Observable
final class AppErrorState {
    /// 変わるたびに期限切れの予約を張り直す
    private(set) var book = ErrorBook() {
        didSet {
            if oldValue != book { scheduleExpiry() }
        }
    }

    /// 一時表示のエラーが期限を迎える時刻に`prune`するTask
    private var expiryTask: Task<Void, Never>?
    /// `retrying`が続き始めた時刻。10秒続いたかの判定は`AppErrorRules`が持ち、ここは持ち回って予約を張るだけ
    private var retryTracker = CaptureRetryTracker() {
        didSet {
            if oldValue != retryTracker { scheduleRetryingCheck() }
        }
    }
    private var retryingCheckTask: Task<Void, Never>?

    static func currentMS() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    /// 期限切れの一時表示は含めない
    var hasActive: Bool {
        !book.active(nowMS: Self.currentMS()).isEmpty
    }

    func set(key: String, message: String) {
        book.set(key: key, message: message, nowMS: Self.currentMS())
    }

    func resolve(key: String) {
        book.resolve(key: key)
    }

    /// serveのeventに応じた出し入れ。`status`の`capture`が`retrying`かどうかも見る
    func apply(event: Event) {
        AppErrorRules.apply(event: event, to: &book, tracker: &retryTracker, nowMS: Self.currentMS())
    }

    func serveStarted() {
        AppErrorRules.serveStarted(&book, nowMS: Self.currentMS())
    }

    /// 一時表示の期限に`prune`する。`prune`で消えれば`book`の変化で再び呼ばれ、残りがあれば次の期限へ張り直る
    private func scheduleExpiry() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let expiryMS = book.nextExpiryMS else { return }
        expiryTask = Task { @MainActor [weak self] in
            let delayMS = max(0, expiryMS - Self.currentMS())
            try? await Task.sleep(nanoseconds: UInt64(delayMS) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.book.prune(nowMS: Self.currentMS())
            // sleepが早く戻って何も消えなかった時は`book`が変わらずdidSetが走らないので、ここで張り直す
            self.scheduleExpiry()
        }
    }

    /// `retrying`が10秒に届く時刻にエラーへ昇格させる。statusは変化した時にしか届かないので、時刻で見直す
    private func scheduleRetryingCheck() {
        retryingCheckTask?.cancel()
        retryingCheckTask = nil
        guard let deadlineMS = AppErrorRules.nextRetryingDeadlineMS(tracker: retryTracker, nowMS: Self.currentMS())
        else { return }
        retryingCheckTask = Task { @MainActor [weak self] in
            let delayMS = max(0, deadlineMS - Self.currentMS())
            try? await Task.sleep(nanoseconds: UInt64(delayMS) * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            AppErrorRules.promoteRetrying(&self.book, tracker: self.retryTracker, nowMS: Self.currentMS())
            // sleepが早く戻った時や、別のsourceの期限が残る時のために張り直す
            self.scheduleRetryingCheck()
        }
    }

    /// Notetake.app自身をログイン項目に登録する。登録済み、または承認待ちなら登録し直さない。
    /// `register()`は繰り返すとシステムのログイン項目の通知が出るので、試すのは起動時（`register: true`）だけにする。
    /// 5秒ごとの監視（`register: false`）は状態を読むだけで、承認や登録が済んだ時にエラーを消す。新しいエラーは作らない
    func checkLoginItem(register: Bool) {
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled, .requiresApproval:
            resolve(key: AppErrorKey.loginItem)
        case .notRegistered, .notFound:
            guard register else { return }
            do {
                try service.register()
                resolve(key: AppErrorKey.loginItem)
            } catch {
                set(
                    key: AppErrorKey.loginItem,
                    message: "ログイン時自動起動の登録に失敗しました: \(error.localizedDescription)")
            }
        @unknown default:
            guard register else { return }
            set(key: AppErrorKey.loginItem, message: "ログイン時自動起動の状態を確認できませんでした")
        }
    }
}
