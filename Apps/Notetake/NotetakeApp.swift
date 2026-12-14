import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appModel = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        appModel.errors.checkLoginItem(register: true)
        appModel.ensureDaemon()
        appModel.startListeningForControl()
    }

    /// daemonへの`quit`送信〜最大2秒の終了待ちはmainスレッドをブロックできないため、
    /// `.terminateLater`で終了を保留し、非同期の`shutdownDaemon()`完了後に終了を再開する。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            // daemonの終了待ちの間に新しい命令（終了中の`start`など）を受けないよう、先に閉じる
            appModel.stopListeningForControl()
            await appModel.shutdownDaemon()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct NotetakeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(appModel: appDelegate.appModel)
        } label: {
            MenuBarLabel(appModel: appDelegate.appModel)
        }
        Settings {
            SettingsView(appModel: appDelegate.appModel)
        }
        Window("ライブ", id: "live") {
            LivePanelView(appModel: appDelegate.appModel)
                .onAppear { appDelegate.appModel.livePanelVisible = true }
                .onDisappear { appDelegate.appModel.livePanelVisible = false }
        }
        .defaultSize(width: 640, height: 480)
        Window("収録の話者", id: "speakers") {
            SpeakersWindowView(appModel: appDelegate.appModel)
        }
        .defaultSize(width: 760, height: 480)
    }
}

/// メニューバーのアイコン。メニューと違い常に存在するviewなので、`notetaked ctl panel`の要求を受けてライブパネルを開く。
/// メニューの中身（`MenuContent`）は開くまで作られず、閉じていると要求を見られないため、ここで見る
private struct MenuBarLabel: View {
    let appModel: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: appModel.hasError ? "exclamationmark.triangle" : "waveform")
            .accessibilityLabel("Notetake")
            .onChange(of: appModel.livePanelOpenRequests) {
                NSApp.activate()
                openWindow(id: "live")
            }
    }
}
