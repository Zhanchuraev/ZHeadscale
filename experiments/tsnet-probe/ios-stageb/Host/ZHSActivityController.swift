#if os(iOS)
import ActivityKit
import SwiftUI
import UIKit
import WidgetKit

@MainActor
final class ZHSActivityController: ObservableObject {
    static let shared = ZHSActivityController()
    @Published private(set) var notice: String?
    @Published private(set) var visible = false
    @Published private(set) var configured: Bool?
    @Published private(set) var permitted = ActivityAuthorizationInfo().areActivitiesEnabled
    @Published private(set) var installed = packagedWidget()
    private var requested = false
    private var checking = false
    private var previous: ZHSWidgetSnapshot?
    private var lastCheck = Date.distantPast
    private var next: ZHSWidgetSnapshot?
    private var foreground = false
    private var controlWaiters: [CheckedContinuation<Void, Never>] = []
    private var tracked: Activity<ZHSExitAttributes>?
    private var settling: Task<Void, Never>?
    private var settlingAt: Date?

    // Reading the plug-in's plist is diagnostic only. Bundle(url:) can fail
    // even though the installed widget is properly registered with iOS.
    private static func packagedWidget() -> Bool {
        guard let folder = Bundle.main.builtInPlugInsURL,
              let children = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return false }
        return children.contains { url in
            guard url.pathExtension == "appex",
                  let bytes = try? Data(contentsOf: url.appendingPathComponent("Info.plist")),
                  let dict = try? PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any],
                  let info = dict["NSExtension"] as? [String: Any] else { return false }
            return info["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension"
        }
    }

    func inspect(refresh: Bool = false) {
        installed = Self.packagedWidget()
        permitted = ActivityAuthorizationInfo().areActivitiesEnabled
        if refresh { WidgetCenter.shared.reloadTimelines(ofKind: ZHSWidgetStore.kind) }
        WidgetCenter.shared.getCurrentConfigurations { [weak self] result in
            let found = try? result.get().contains { $0.kind == ZHSWidgetStore.kind }
            Task { @MainActor [weak self] in self?.configured = found }
        }
    }

    // A physical path refresh briefly withdraws the routes. Keep the existing
    // activity through that transition. Never create one from a pending setting.
    func reconcile(_ state: ZHSWidgetSnapshot, rechecking: Bool = false) {
        if rechecking, previous?.hasExitActivity == true, !state.hasExitActivity {
            if settlingAt == nil {
                settlingAt = Date()
                settling = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard !Task.isCancelled, let self, self.settlingAt != nil else { return }
                    self.reconcile(state)
                }
            }
            return
        }
        cancelSettling()
        let nowActive = UIApplication.shared.applicationState == .active
        let wasActive = foreground
        foreground = nowActive
        let interval = Date().timeIntervalSince(lastCheck)
        guard previous?.samePresentation(as: state) != true || wasActive != nowActive ||
                (state.hasExitActivity && (interval < 0 || interval > 15)) else { return }
        lastCheck = Date()
        previous = state
        next = state
        guard !checking else { return }
        checking = true
        Task { @MainActor in await self.drain() }
    }

    private func cancelSettling() {
        settling?.cancel()
        settling = nil
        settlingAt = nil
    }

    // Only a confirmed LiveActivityIntent.perform() may pass mayStart=true.
    // Stay in its task until ActivityKit finishes. A queued status poll must
    // neither replace this confirmation nor inherit background launch rights.
    func syncAfterControl(_ state: ZHSWidgetSnapshot, mayStart: Bool) async {
        cancelSettling()
        next = nil
        previous = state
        foreground = UIApplication.shared.applicationState == .active
        lastCheck = Date()
        if checking {
            await withCheckedContinuation { controlWaiters.append($0) }
        } else {
            checking = true
        }
        await sync(state, mayStart: mayStart)
        await drain()
    }

    // MainActor is reentrant at update/end. Hand off ownership to the next
    // intent first, then process the latest ordinary report, if any.
    private func drain() async {
        while controlWaiters.isEmpty, let state = next {
            next = nil
            await sync(state, mayStart: false)
        }
        if controlWaiters.isEmpty {
            checking = false
        } else {
            controlWaiters.removeFirst().resume()
        }
    }

    func retry() {
        inspect(refresh: true)
        guard settlingAt == nil else { return }
        requested = false
        lastCheck = .distantPast
        // The retry button also requests a fresh report from PacketTunnel.
        // Never start a new activity from a report cached before suspension.
        if foreground, let state = previous, state.hasExitActivity, state.valid(at: Date()),
           Date().timeIntervalSince(state.updatedAt) <= 20 {
            previous = nil
            reconcile(state)
        } else {
            notice = "Проверяю состояние раздачи…"
        }
    }

    func becameActive() {
        // Wait for a fresh report from PacketTunnel before starting or
        // resuming anything. A cached toggle alone is not proof of sharing.
        foreground = false
        lastCheck = .distantPast
        permitted = ActivityAuthorizationInfo().areActivitiesEnabled
    }

    private func sync(_ state: ZHSWidgetSnapshot, mayStart: Bool) async {
        typealias Live = Activity<ZHSExitAttributes>
        var live = Live.activities.filter {
            $0.activityState == .active || $0.activityState == .stale
        }
        // A newly requested activity can precede its appearance in activities.
        if let tracked, tracked.activityState == .active || tracked.activityState == .stale,
           !live.contains(where: { $0.id == tracked.id }) {
            live.insert(tracked, at: 0)
        }
        tracked = live.first
        guard state.hasExitActivity else {
            tracked = nil
            requested = false
            visible = false
            notice = nil
            for item in live { await item.end(nil, dismissalPolicy: .immediate) }
            return
        }
        guard state.valid(at: Date()) else { return }
        permitted = ActivityAuthorizationInfo().areActivitiesEnabled
        guard permitted else {
            requested = false
            visible = false
            notice = "Разрешите «Эфир активности» в настройках ZHeadscale на iPhone."
            return
        }
        let prior = live.first?.content.state
        let started = state.activityStart(previousStart: prior?.phaseStartedAt, wasPaused: prior?.paused)
        let value = ZHSExitAttributes.ContentState(subnetCount: state.subnetCount, paused: state.pausedAt != nil,
                                                 canPause: state.canPause, phaseStartedAt: started,
                                                 warning: state.warning, routeCount: state.routeCount)
        let content = ActivityContent(state: value, staleDate: Date().addingTimeInterval(1800))
        if let item = live.first {
            notice = nil
            visible = true
            requested = true
            if item.activityState == .stale || item.content.state != value ||
                    (item.content.staleDate ?? .distantPast) < Date().addingTimeInterval(900) {
                await item.update(content)
            }
            for duplicate in live.dropFirst() { await duplicate.end(nil, dismissalPolicy: .immediate) }
            return
        }
        visible = false
        guard !requested || mayStart else {
            notice = "Эфир завершён. Его можно запустить снова."
            return
        }
        guard mayStart || UIApplication.shared.applicationState == .active else { return }
        do {
            let created = try Live.request(attributes: ZHSExitAttributes(startedAt: started), content: content, pushType: nil)
            tracked = created
            notice = nil
            requested = true
            visible = created.activityState == .active || created.activityState == .stale
            if !visible { notice = "iOS приняла запрос, но эфир пока не активен." }
        } catch {
            let failure = error as NSError
            let detail = installed ? "Проверьте разрешение и подпись виджета." : "Проверьте, сохранилось ли расширение ZHeadscaleWidgets.appex при подписи."
            notice = "Не удалось запустить эфир. \(detail) Код \(failure.domain) (\(failure.code))."
        }
    }
}
#endif
