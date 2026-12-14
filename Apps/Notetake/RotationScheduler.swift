import Foundation
import NotetakeCore

/// 自動区切りの待ちの`Task`。設定変更・収録状態の変化のたびに張り直す。
/// `ContinuousClock`で待つため、Macがスリープしている間も時間は経過し続け、
/// スリープ復帰時点で既に期限を過ぎていればその直後に区切られる（`Task.sleep`はほぼ即座に返る）。
/// 同じ収録開始時刻からの再計算になるため、間隔の変更は次の区切り予定に即座に反映される
@MainActor
final class RotationScheduler {
    private var task: Task<Void, Never>?
    private var due: Date?

    /// 次の区切り期限（無ければnil）を返し、その時刻に`fire`を呼ぶ。収録中でない・間隔が0なら予約せずnil
    func schedule(
        isRecording: Bool, recordingStartedAt: Date?, intervalHours: Double, fire: @escaping @MainActor () -> Void
    ) -> Date? {
        cancel()
        guard isRecording, let start = recordingStartedAt,
              let due = RotationSchedule.nextRotation(recordingStartedAt: start, intervalHours: intervalHours)
        else { return nil }
        self.due = due
        task = Task { @MainActor [weak self] in
            let delay = max(0, due.timeIntervalSinceNow)
            try? await Task.sleep(until: .now + .seconds(delay), clock: .continuous)
            guard !Task.isCancelled, let self, self.due == due else { return }
            fire()
        }
        return due
    }

    func cancel() {
        task?.cancel()
        task = nil
        due = nil
    }
}
