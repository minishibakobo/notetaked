import BackgroundTasks
import Foundation
import UIKit

/// `BGContinuedProcessingTask`（iOS 26）。前面で始めた確定が、前面を離れても続くようにし、進み具合をtaskの進み具合へ出す。
/// 継続を得られなくても（拒否・simulator・設定で無効）確定は前面で続く。
///
/// 識別子: SDKのヘッダは「識別子の接頭辞にbundle IDを含め、末尾を`.*`にする」と書くため、
/// bundle ID（`io.github.bash0c7.notetake.ios`）に続けた`...ios.finalize.*`を許可・登録して提出する。
/// ワイルドカードの登録が受け付けられなければ、固定の`...ios.finalize`で提出する
/// （どちらがこの環境で通るかは実機でしか分からないため、両方を許可・登録している）
@MainActor
final class ContinuedProcessingBridge {
    static let wildcardIdentifier = "io.github.bash0c7.notetake.ios.finalize.*"
    static let fixedIdentifier = "io.github.bash0c7.notetake.ios.finalize"

    /// 登録は一度だけ（同じ識別子を2度登録するとappが落とされる）。登録した識別子はprocessで共通
    private static var registered: Registration?

    private enum Registration {
        case wildcard
        case fixed
        case rejected
    }

    /// 継続が打ち切られた（時間切れ・資源不足）時に、進めている仕事を止める側が結ぶ
    var onExpired: @MainActor () -> Void = {}
    private var task: BGContinuedProcessingTask?
    private var requested = false

    func begin(summary: String) {
        guard UIApplication.shared.applicationState == .active, !requested else { return }
        guard let registration = Self.register(for: self) else { return }
        requested = true
        let identifier =
            registration == .wildcard
            ? Self.fixedIdentifier + "." + UUID().uuidString.prefix(8) : Self.fixedIdentifier
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: summary, subtitle: "準備中")
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            requested = false
            Diag.log("finalize: 継続の要求を出せません（前面でだけ続けます）: \(error)")
        }
    }

    func update(fraction: Double, subtitle: String) {
        guard let task else { return }
        task.progress.totalUnitCount = 1_000
        task.progress.completedUnitCount = Int64((min(1, max(0, fraction)) * 1_000).rounded())
        task.updateTitle("文字起こしの確定", subtitle: subtitle)
    }

    func end(success: Bool) {
        requested = false
        guard let task else { return }
        self.task = nil
        task.setTaskCompleted(success: success)
    }

    fileprivate func attach(_ newTask: BGContinuedProcessingTask) {
        guard requested else {
            newTask.setTaskCompleted(success: true)
            return
        }
        task = newTask
        newTask.progress.totalUnitCount = 1_000
        let box = WeakBridge(self)
        newTask.expirationHandler = {
            Task { @MainActor in box.value?.expired() }
        }
    }

    private func expired() {
        let expiredTask = task
        task = nil
        requested = false
        onExpired()
        expiredTask?.setTaskCompleted(success: false)
    }

    private static func register(for bridge: ContinuedProcessingBridge) -> Registration? {
        if let registered {
            return registered == .rejected ? nil : registered
        }
        let box = WeakBridge(bridge)
        let handler: @Sendable (BGTask) -> Void = { task in
            let wrapped = UncheckedTaskBox(task)
            Task { @MainActor in
                guard let continued = wrapped.task as? BGContinuedProcessingTask, let bridge = box.value else {
                    wrapped.task.setTaskCompleted(success: false)
                    return
                }
                bridge.attach(continued)
            }
        }
        // 許可した識別子には全て登録する（登録の無い許可済みの識別子を残さない）。提出にはワイルドカードを優先する
        let wildcard = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: wildcardIdentifier, using: nil, launchHandler: handler)
        let fixed = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: fixedIdentifier, using: nil, launchHandler: handler)
        registered = wildcard ? .wildcard : (fixed ? .fixed : .rejected)
        if registered == .rejected { Diag.log("finalize: 継続の登録が受け付けられません（前面でだけ続けます）") }
        return registered == .rejected ? nil : registered
    }
}

private final class WeakBridge: @unchecked Sendable {
    weak var value: ContinuedProcessingBridge?
    init(_ value: ContinuedProcessingBridge) { self.value = value }
}

private final class UncheckedTaskBox: @unchecked Sendable {
    let task: BGTask
    init(_ task: BGTask) { self.task = task }
}
