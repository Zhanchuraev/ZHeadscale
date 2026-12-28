import Foundation

@main
enum WidgetTests {
    static func main() throws {
        let date = Date(timeIntervalSince1970: 100)
        let routers = ZRoutersSnapshot(date: date, rows: [.init(name: "Router", online: true, accessible: true, temperature: 54, alerts: 1)])
        let fleet = ZRoutersSnapshot(date: date, rows: routers.rows + [
            .init(name: "Online", online: true, accessible: true, temperature: nil, alerts: 0),
            .init(name: "Offline", online: false, accessible: false, temperature: nil, alerts: 0),
            .init(name: "Denied", online: true, accessible: false, temperature: nil, alerts: 0)
        ])
        var view = ZRoutersSnapshot.Selection()
        view.advance(filter: false)
        precondition(view.page == 1 && view.rows(in: fleet).count == 4)
        view.advance(filter: true)
        precondition(view.page == 0 && view.rows(in: fleet).map(\.name) == ["Router", "Offline", "Denied"])
        view.advance(filter: true)
        precondition(view.rows(in: fleet).count == 4 && !fleet.fresh(at: fleet.expires))
        precondition(routers.fresh(at: date) && !routers.fresh(at: date.addingTimeInterval(-1)))
        precondition(!routers.fresh(at: routers.expires) && routers.fresh(at: date.addingTimeInterval(899)))
        precondition(ZHSWidgetRoute(url: URL(string: "zheadscale://health")!) == .health)
        func state(_ up: Bool, _ phase: String, _ id: String = "", paused: Bool = false) -> ZHSWidgetSnapshot {
            .make(connected: up, phase: phase, exitID: id, subnets: "10.0.0.0/24, 192.168.0.0/24",
                  since: date, pausedAt: paused ? date : nil, independent: true, now: date)
        }
        let receiving = ZHSWidgetSnapshot.make(connected: true, phase: "disabled", exitID: "", subnets: "",
                                               since: date, now: date, routeCount: 4, externalRoutes: true)
        let suspendedRoutes = ZHSWidgetSnapshot.make(connected: true, phase: "disabled", exitID: "", subnets: "",
                                                    since: date, now: date, externalRoutes: false)
        let disable = ZHSControlCommand.routesPause
        let enable = ZHSControlCommand.routesResume
        precondition(disable.decision(receiving, requested: false, remote: false) == .apply)
        precondition(disable.decision(suspendedRoutes, requested: false, remote: false) == .satisfied)
        precondition(enable.decision(receiving, requested: false, remote: false) == .satisfied)
        precondition(enable.decision(suspendedRoutes, requested: false, remote: true) == .unavailable)
        precondition(enable.decision(.offline, requested: false, remote: false) == .unavailable)
        precondition(disable.decision(state(true, "disabled"), requested: false, remote: false) == .unavailable)
        precondition(!disable.confirmed(suspendedRoutes, pauseDate: nil, settled: false))
        precondition(disable.confirmed(suspendedRoutes, pauseDate: nil, settled: true))
        precondition(enable.confirmed(receiving, pauseDate: nil, settled: true))
        precondition(receiving.requiresReload(after: suspendedRoutes))
        let pinToken = UUID().uuidString
        func pinned(_ enabled: Bool, global: Bool = true, exit: String = "") -> ZHSWidgetSnapshot {
            .make(connected: true, phase: "disabled", exitID: exit, subnets: "", since: date, now: date,
                  routeCount: 3, externalRoutes: global, listToken: pinToken, listEnabled: enabled)
        }
        let on = pinned(true), off = pinned(false)
        for (command, prior, next) in [(ZHSControlCommand.listPause, on, off), (.listResume, off, on)] {
            precondition(command.changesList && command.changesRoutes)
            precondition(command.decision(prior, requested: false, remote: false) == .apply)
            precondition(command.decision(next, requested: false, remote: false) == .satisfied)
            for stale in [receiving, .offline, pinned(true, global: false), pinned(false, exit: "other")] {
                precondition(command.decision(stale, requested: false, remote: false) == .unavailable)
            }
            precondition(command.decision(prior, requested: false, remote: true) == .unavailable)
            precondition(!command.confirmed(next, pauseDate: nil, settled: false, listToken: pinToken))
            precondition(!command.confirmed(prior, pauseDate: nil, settled: true, listToken: pinToken))
            precondition(!command.confirmed(next, pauseDate: nil, settled: true, listToken: UUID().uuidString))
            precondition(command.confirmed(next, pauseDate: nil, settled: true, listToken: pinToken))
            precondition(next.requiresReload(after: prior))
        }
        let sharing = state(true, "exit")
        precondition(sharing.servingExit && sharing.subnetCount == 2 && sharing.canPause && sharing.hasExitActivity)
        let routes = ZHSWidgetSnapshot.make(connected: true, phase: "exit", exitID: "", subnets: "",
            since: date, now: date, routeCount: 17)
        var alert = routes
        alert.warning = true
        precondition(routes.detail == "Маршрутов 17" && alert.detail.contains("соединение"))
        precondition(alert.requiresReload(after: routes))
        precondition(ZHSWidgetRoute(url: URL(string: "zheadscale://routers")!) == .routers)
        let remote = state(true, "exit", "17")
        precondition(!remote.servingExit && remote.usingExit && remote.subnetCount == 0)
        let down = state(false, "exit")
        precondition(!down.servingExit && down.since == nil && down.subnetCount == 0 && down.transport.isEmpty)
        precondition(!state(true, "applying").servingExit && !state(true, "advertising").servingExit)
        precondition(sharing.samePresentation(as: state(true, "exit")))
        let paused = state(true, "advertising", paused: true)
        precondition(paused.hasExitActivity && paused.pausedAt == date && !paused.servingExit)
        precondition(paused.subnetCount == 2 && !paused.canPause && !sharing.samePresentation(as: paused))
        precondition(!state(false, "disabled", paused: true).hasExitActivity)
        precondition(!state(true, "failed", paused: true).hasExitActivity)
        precondition(!state(true, "disabled", "17", paused: true).hasExitActivity)
        precondition(!state(true, "disabled").hasExitActivity)
        precondition(state(true, "disabled").primaryAction == .start)
        precondition(state(true, "advertising").primaryAction == .start)
        for phase in ["applying", "waiting", "failed", "invalid"] {
            precondition(state(true, phase).primaryAction == .exit)
        }
        precondition(down.primaryAction == .exit && remote.primaryAction == .exit)
        precondition(sharing.primaryAction == .pause && paused.primaryAction == .resume)
        precondition(sharing.valid(at: date) && !sharing.valid(at: date.addingTimeInterval(-1)))
        precondition(!sharing.valid(at: date.addingTimeInterval(ZHSWidgetSnapshot.lifetime)))
        let local = state(true, "advertising")
        let linked = ZHSWidgetSnapshot.make(connected: true, phase: "exit", exitID: "", subnets: "lan", since: date)
        precondition(sharing.quickExitAction == .pause && linked.quickExitAction == .stop)
        precondition(paused.quickExitAction == .resume && paused.detail == "VPN · 2 подсети")
        for unavailable in [down, remote, local, state(true, "waiting"), state(true, "applying")] {
            precondition(unavailable.quickExitAction == nil)
        }
        precondition(down.detail.isEmpty && remote.detail == "Через Exit Node")
        for (n, expected) in [(0, "VPN"), (1, "VPN · 1 подсеть"), (4, "VPN · 4 подсети"),
                              (11, "VPN · 11 подсетей"), (14, "VPN · 14 подсетей"),
                              (21, "VPN · 21 подсеть"), (22, "VPN · 22 подсети"), (113, "VPN · 113 подсетей")] {
            precondition(ZHSWidgetSnapshot.networkDetail("VPN", subnetCount: n) == expected)
        }
        print("PASS: quick exit controls and route counts during pause")
        func decide(_ action: ZHSControlCommand, _ snapshot: ZHSWidgetSnapshot,
                    remote: Bool = false) -> ZHSControlCommand.Decision {
            action.decision(snapshot, requested: snapshot.servingExit, remote: remote)
        }
        precondition(decide(.start, local) == .apply && decide(.start, sharing) == .satisfied)
        precondition(decide(.start, remote) == .unavailable && decide(.start, local, remote: true) == .unavailable)
        precondition(decide(.pause, sharing) == .apply && decide(.pause, paused) == .satisfied)
        precondition(decide(.pause, linked) == .unavailable && decide(.pause, local) == .unavailable)
        precondition(decide(.resume, paused) == .apply && decide(.resume, local) == .unavailable)
        precondition(decide(.resume, paused, remote: true) == .unavailable && decide(.start, paused) == .unavailable)
        precondition(decide(.stop, paused) == .apply && decide(.stop, sharing) == .apply)
        precondition(decide(.stop, local) == .satisfied)
        precondition(decide(.connect, down) == .apply && decide(.disconnect, down) == .satisfied)
        precondition(decide(.connect, local) == .satisfied && decide(.disconnect, local) == .apply)
        precondition(decide(.refresh, down) == .satisfied && decide(.refresh, local) == .satisfied)
        for action in [ZHSControlCommand.start, .pause, .resume, .stop] {
            precondition(decide(action, .offline) == .unavailable)
            precondition(!action.confirmed(sharing, pauseDate: date, settled: false))
        }
        precondition(ZHSControlCommand.pause.confirmed(paused, pauseDate: date, settled: true))
        precondition(!ZHSControlCommand.pause.confirmed(paused, pauseDate: date.addingTimeInterval(-1), settled: true))
        precondition(ZHSControlCommand.stop.confirmed(local, pauseDate: nil, settled: true))
        precondition(!ZHSControlCommand.stop.confirmed(paused, pauseDate: nil, settled: true))
        precondition(ZHSControlCommand.resume.confirmed(sharing, pauseDate: nil, settled: true))
        precondition(!ZHSControlCommand.start.confirmed(remote, pauseDate: nil, settled: true))
        print("PASS: seven direct controls, stale commands, remote exits, duplicate taps and asynchronous confirmation")
        let savedLAN: [String: Any] = ["enabled": true, "ssid": "example", "binding": "temporary",
            "kind": "wifi", "interface": "en0", "subnet": "192.0.2.13/32,192.0.2.80/29", "extra": 7]
        let active = ZHSControlCommand.start.gatewayChange(savedLAN)!
        let idle = ZHSControlCommand.pause.gatewayChange(active, at: date)!
        let resumedSettings = ZHSControlCommand.resume.gatewayChange(idle)!
        let stopped = ZHSControlCommand.stop.gatewayChange(resumedSettings)!
        for var settings in [active, idle, resumedSettings, stopped] {
            for field in ["exit", "independentExit", "exitPausedAt"] { settings.removeValue(forKey: field) }
            let expected = try JSONSerialization.data(withJSONObject: savedLAN, options: .sortedKeys)
            let actual = try JSONSerialization.data(withJSONObject: settings, options: .sortedKeys)
            precondition(actual == expected)
        }
        precondition(idle["exitPausedAt"] as? Date == date && idle["exit"] as? Bool == false)
        precondition(resumedSettings["exitPausedAt"] == nil && resumedSettings["exit"] as? Bool == true)
        precondition(stopped["exit"] as? Bool == false && stopped["exitPausedAt"] == nil)
        precondition(ZHSControlCommand.stop.gatewayChange(idle)?["exitPausedAt"] == nil)
        precondition(ZHSControlCommand.pause.gatewayChange(["exit": true, "independentExit": false]) == nil)
        for command in [ZHSControlCommand.refresh, .disconnect, .connect] {
            precondition(command.gatewayChange(savedLAN) == nil)
        }
        print("PASS: LAN scope, temporary binding and extra settings preserved across all exit controls")
        let lateRead = date.addingTimeInterval(10 * 60)
        let refresh = sharing.nextRefresh(after: lateRead)
        precondition(refresh > lateRead && refresh < sharing.expiresAt)
        precondition(sharing.nextRefresh(after: refresh) == sharing.expiresAt)
        precondition(sharing.nextRefresh(after: sharing.expiresAt) > sharing.expiresAt)
        func heartbeat(at now: Date) -> ZHSWidgetSnapshot {
            .make(connected: true, phase: "exit", exitID: "", subnets: "a,b",
                  since: date, independent: true, now: now)
        }
        precondition(sharing.requiresReload(after: nil) && paused.requiresReload(after: sharing))
        precondition(!heartbeat(at: lateRead).requiresReload(after: sharing))
        precondition(heartbeat(at: sharing.expiresAt).requiresReload(after: sharing))
        precondition(heartbeat(at: date.addingTimeInterval(-1)).requiresReload(after: sharing))
        let later = date.addingTimeInterval(36)
        let suspended = ZHSWidgetSnapshot.make(connected: true, phase: "disabled", exitID: "",
            subnets: "", since: date, pausedAt: later, now: later)
        precondition(suspended.timerStart == later && suspended.hasExitActivity)
        precondition(sharing.timerStart == date && down.timerStart == nil)
        let resumed = ZHSWidgetSnapshot.make(connected: true, phase: "exit", exitID: "",
            subnets: "", since: later, independent: true, now: later)
        precondition(resumed.hasExitActivity && resumed.primaryAction == .pause && resumed.timerStart == later)
        let uncertain = ZHSWidgetSnapshot.make(connected: true, phase: "exit", exitID: "",
            subnets: "", since: later.addingTimeInterval(90), independent: true, now: later)
        precondition(uncertain.timerStart == nil)
        precondition(uncertain.activityStart(previousStart: nil, wasPaused: nil) == later)
        precondition(uncertain.activityStart(previousStart: date, wasPaused: false) == date)
        precondition(uncertain.activityStart(previousStart: date, wasPaused: true) == later)
        precondition(uncertain.activityStart(previousStart: later.addingTimeInterval(2), wasPaused: false) == later)
        precondition(suspended.activityStart(previousStart: date, wasPaused: false) == later)
        for route in ["start", "pause", "resume", "stop", "exit", "files"] {
            precondition(ZHSWidgetRoute(url: URL(string: "zheadscale://" + route)!)?.rawValue == route)
        }
        for link in ["https://stop", "zheadscale://resume?auto=1", "zheadscale://user@stop", "zheadscale://pause/x",
                     "zheadscale://start?yes", "zheadscale://start#go", "zheadscale://start:123", "zheadscale://start/foo"] {
            precondition(ZHSWidgetRoute(url: URL(string: link)!) == nil)
        }
        let data = try JSONEncoder().encode(sharing)
        let decoded = try JSONDecoder().decode(ZHSWidgetSnapshot.self, from: data)
        precondition(decoded == sharing && !String(decoding: data, as: UTF8.self).contains("192.168."))
        print("Widget state and Exit Node transitions passed")
    }
}
