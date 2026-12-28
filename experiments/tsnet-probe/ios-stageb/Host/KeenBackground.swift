#if os(iOS)
import BackgroundTasks
import UIKit

@MainActor
final class ZRouterRefresh {
    static let shared = ZRouterRefresh()
    static let identifier = "tech.zhanchuraev.zheadscale.router-refresh"
    private weak var active: ZKeenManager?
    private var registered = false

    func register() {
        guard !registered else { return }
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { task in
            Task { @MainActor in ZRouterRefresh.shared.receive(task) }
        }
    }

    func schedule(_ owner: ZKeenManager) -> Bool {
        guard registered, UIApplication.shared.backgroundRefreshStatus != .denied else { return false }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
        request.earliestBeginDate = Date(timeIntervalSinceNow: saving ? 3600 : 900)
        do {
            try BGTaskScheduler.shared.submit(request)
            active = owner
            return true
        } catch { return false }
    }

    func detach(_ owner: ZKeenManager) {
        if owner === active { active = nil }
    }

    private func receive(_ task: BGTask) {
        // Only a live, opted-in view owns the ephemeral authenticated client.
        // A cold start must never reconstruct or persist a panel credential.
        guard let owner = active, owner.signedIn, owner.widget, owner.refreshInBackground else {
            task.setTaskCompleted(success: true)
            return
        }
        let scheduled = schedule(owner)
        let work = Task { @MainActor in
            var success = false
            defer {
                if !scheduled { owner.setBackground(false) }
                task.setTaskCompleted(success: success && !Task.isCancelled)
            }
            do {
                try Task.checkCancellation()
                if !owner.busy && !ProcessInfo.processInfo.isLowPowerModeEnabled {
                    try await owner.backgroundRead()
                }
                success = true
            } catch { /* Leave the time of the last verified snapshot intact. */ }
        }
        task.expirationHandler = { work.cancel() }
    }
}

// Short, expiring time only for a transfer the user already started.
@MainActor
final class ZTransferTime {
    private var id = UIBackgroundTaskIdentifier.invalid
    init(expire: @escaping @MainActor () -> Void) {
        id = UIApplication.shared.beginBackgroundTask(withName: "USB sync") { [weak self] in
            guard let self, self.id != .invalid else { return }
            expire()
            self.finish()
        }
    }
    func finish() {
        guard id != .invalid else { return }
        let old = id
        id = .invalid
        UIApplication.shared.endBackgroundTask(old)
    }
}
#endif
