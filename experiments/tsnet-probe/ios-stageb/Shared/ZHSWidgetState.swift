import Foundation

// No tunnel keys, addresses, SSIDs, route prefixes or peer names go to the widget.
struct ZHSWidgetSnapshot: Codable, Equatable {
    let connected: Bool
    let servingExit: Bool
    let usingExit: Bool
    let updatedAt: Date
    let since: Date?
    let subnetCount: Int
    let pausedAt: Date?
    let canPause: Bool
    // Optional to accept snapshots saved before this action existed.
    let canStart: Bool?
    var warning: Bool? = nil
    var routeCount: Int? = nil
    // Nil when this profile has no explicit sources or is changing.
    var externalRoutes: Bool? = nil
    // Random identifier for a pin, never a source ID or a list name.
    var listToken: String? = nil
    var listEnabled: Bool? = nil
    var transport: String { connected ? "WireGuard" : "" }
    var hasExitActivity: Bool { servingExit || pausedAt != nil }
    static var offline: Self { .make(connected: false, phase: "disabled", exitID: "", subnets: "", since: nil) }
    static let lifetime: TimeInterval = 15 * 60
    var expiresAt: Date { updatedAt.addingTimeInterval(Self.lifetime) }

    func valid(at date: Date) -> Bool {
        date >= updatedAt && date < expiresAt
    }

    // WidgetKit may read a snapshot several minutes after the tunnel wrote it.
    // Ask for another read after its next heartbeat, before the fallback entry.
    func nextRefresh(after date: Date) -> Date {
        guard valid(at: date) else { return date.addingTimeInterval(Self.lifetime) }
        let early = expiresAt.addingTimeInterval(-2 * 60)
        return early > date ? early : expiresAt
    }

    // Resume after a missed heartbeat or a clock adjustment, even if the
    // visible values are identical. A fallback entry may already be on screen.
    func requiresReload(after previous: Self?) -> Bool {
        guard let previous else { return true }
        return !previous.valid(at: updatedAt) || !samePresentation(as: previous)
    }

    // Pausing and resuming start a new interval. Never display a countdown
    // after a manual clock adjustment or a stale report from the extension.
    var timerStart: Date? {
        guard connected, let start = pausedAt ?? since, start <= updatedAt else { return nil }
        return start
    }

    func activityStart(previousStart: Date?, wasPaused: Bool?) -> Date {
        if let timerStart { return timerStart }
        if let previousStart, previousStart <= updatedAt, wasPaused == (pausedAt != nil) {
            return previousStart
        }
        return updatedAt
    }

    var primaryAction: ZHSWidgetRoute {
        guard connected, !usingExit else { return .exit }
        if pausedAt != nil { return .resume }
        if servingExit { return canPause ? .pause : .exit }
        return canStart == true ? .start : .exit
    }

    // A LAN-bound exit can be stopped but cannot be paused independently.
    // A remembered preference or a pending remote exit is never a live action.
    var quickExitAction: ZHSWidgetRoute? {
        guard connected, !usingExit, hasExitActivity else { return nil }
        switch primaryAction {
        case .pause: return .pause
        case .resume: return .resume
        default: return .stop
        }
    }

    // Avoid losing the local-route indication while Internet sharing is paused.
    static func networkDetail(_ transport: String, subnetCount: Int) -> String {
        let name = transport.trimmingCharacters(in: .whitespacesAndNewlines)
        guard subnetCount > 0 else { return name }
        let unit: String
        switch (subnetCount % 100, subnetCount % 10) {
        case (11...14, _): unit = "подсетей"
        case (_, 1): unit = "подсеть"
        case (_, 2...4): unit = "подсети"
        default: unit = "подсетей"
        }
        let subnets = "\(subnetCount) \(unit)"
        return name.isEmpty ? subnets : "\(name) · \(subnets)"
    }

    var detail: String {
        guard connected else { return "" }
        if warning == true { return "Проверьте соединение" }
        if usingExit { return "Через Exit Node" }
        if externalRoutes == false { return "Маршруты на паузе" }
        if let routeCount, routeCount > 0 {
            return Self.networkDetail("Маршрутов \(routeCount)", subnetCount: subnetCount)
        }
        return Self.networkDetail(pausedAt == nil ? transport : "VPN", subnetCount: subnetCount)
    }

    static func make(connected: Bool, phase: String, exitID: String, subnets: String,
                     since: Date?, pausedAt: Date? = nil, independent: Bool = false, now: Date = Date(),
                     warning: Bool = false, routeCount: Int = 0, externalRoutes: Bool? = nil,
                     listToken: String? = nil, listEnabled: Bool? = nil) -> Self {
        let hasPin = connected && exitID.isEmpty && externalRoutes == true &&
            UUID(uuidString: listToken ?? "") != nil && listEnabled != nil
        let serving = connected && phase == "exit" && exitID.isEmpty
        let advertising = connected && (phase == "advertising" || serving)
        let count = advertising ? subnets.split(separator: ",").filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count : 0
        let paused = connected && exitID.isEmpty && ["waiting", "advertising", "disabled"].contains(phase)
        return Self(connected: connected, servingExit: serving, usingExit: connected && !exitID.isEmpty,
                    updatedAt: now, since: connected ? since : nil, subnetCount: count,
                    pausedAt: paused ? pausedAt : nil, canPause: serving && independent,
                    canStart: connected && exitID.isEmpty && pausedAt == nil &&
                        (phase == "disabled" || phase == "advertising"),
                    warning: connected && warning ? true : nil,
                    routeCount: connected && routeCount > 0 ? routeCount : nil,
                    externalRoutes: connected && exitID.isEmpty ? externalRoutes : nil,
                    listToken: hasPin ? listToken : nil, listEnabled: hasPin ? listEnabled : nil)
    }

    func samePresentation(as other: Self) -> Bool {
        warning == other.warning && routeCount == other.routeCount &&
        listToken == other.listToken && listEnabled == other.listEnabled &&
        connected == other.connected && servingExit == other.servingExit &&
        usingExit == other.usingExit && since == other.since && externalRoutes == other.externalRoutes &&
        pausedAt == other.pausedAt && canPause == other.canPause &&
        canStart == other.canStart && subnetCount == other.subnetCount
    }
}

struct ZTunnelStop: Codable {
    let date: Date
    let reason: Int
    let warning: Bool
    var exitUnavailable: Bool? = nil
    var incidents: Int? = nil
    var lastSuccess: Date? = nil

    var context: String {
        var lines: [String] = []
        if let incidents, incidents > 0 { lines.append("Сбоев за сеанс · \(incidents)") }
        if let lastSuccess {
            let age = date.timeIntervalSince(lastSuccess)
            if (0..<86400).contains(age) { lines.append("Последний успешный тест за \(Int(age)) с до отключения") }
        }
        if exitUnavailable == true { lines.append("Узел выхода был недоступен") }
        return lines.joined(separator: "\n")
    }

    func recent(at time: Date, window: TimeInterval) -> Bool {
        let age = time.timeIntervalSince(date)
        return age >= 0 && age < window
    }
}

struct ZRoutersSnapshot: Codable {
    static let kind = "ZHeadscaleRouters"
    struct Row: Codable {
        let name: String
        let online, accessible: Bool
        let temperature: Int?
        let alerts: Int
    }
    struct Selection: Codable {
        var warningsOnly = false
        var page = 0

        func rows(in value: ZRoutersSnapshot) -> [Row] {
            warningsOnly ? value.rows.filter { !$0.online || !$0.accessible || $0.alerts > 0 } : value.rows
        }
        mutating func advance(filter: Bool) {
            if filter { warningsOnly.toggle(); page = 0 }
            else { page = (0...1_000_000).contains(page) ? page + 1 : 0 }
        }
    }
    let date: Date
    let rows: [Row]
    var expires: Date { date.addingTimeInterval(900) }
    func fresh(at time: Date) -> Bool {
        time >= date && time < expires && (1...129).contains(rows.count)
    }
}

// A URL selects a confirmation screen. It never changes the VPN on its own.
enum ZHSWidgetRoute: String, Identifiable {
    case exit, files, routers, health, start, pause, resume, stop
    var id: String { rawValue }
    init?(url: URL) {
        guard url.scheme?.lowercased() == "zheadscale", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.path.isEmpty || url.path == "/" else { return nil }
        self.init(rawValue: host)
    }
}

#if os(iOS)
import ActivityKit
import WidgetKit

@available(iOS 16.1, *)
struct ZHSExitAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let subnetCount: Int
        let paused: Bool
        let canPause: Bool
        let phaseStartedAt: Date
        var warning: Bool? = nil
        var routeCount: Int? = nil
    }
    let startedAt: Date
}

enum ZHSWidgetStore {
    static let kind = "ZHeadscaleVPN"
    static let container: URL? = {
        guard var identifier = Bundle.main.bundleIdentifier else { return nil }
        for suffix in [".PacketTunnel", ".ZHeadscaleWidgets"] where identifier.hasSuffix(suffix) {
            identifier.removeLast(suffix.count)
        }
        // Optional when re-signing. A missing group must never prevent VPN startup.
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group." + identifier)?
            .appendingPathComponent("vpn-status-v1.json", isDirectory: false)
    }()

    // Only the last stop code, time and aggregate health indicators cross processes.
    private static var stopURL: URL? {
        container?.deletingLastPathComponent().appendingPathComponent("vpn-stop-v1.json")
    }
    static func recordStop(_ event: ZTunnelStop?) {
        guard let file = stopURL else { return }
        guard let event else { try? FileManager.default.removeItem(at: file); return }
        try? JSONEncoder().encode(event).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func lastStop() -> ZTunnelStop? {
        guard let file = stopURL, let data = try? Data(contentsOf: file), data.count < 512 else { return nil }
        return try? JSONDecoder().decode(ZTunnelStop.self, from: data)
    }

    static var routersURL: URL? {
        container?.deletingLastPathComponent().appendingPathComponent("router-overview-v1.json")
    }

    // Navigation uses a separate, non-sensitive record. An intent must
    // neither extend the lifetime of a snapshot nor restore a cleared one.
    private static var selectionURL: URL? {
        container?.deletingLastPathComponent().appendingPathComponent("router-selection-v1.json")
    }
    static func routerSelection() -> ZRoutersSnapshot.Selection {
        guard let url = selectionURL, let data = try? Data(contentsOf: url), data.count < 128,
              let value = try? JSONDecoder().decode(ZRoutersSnapshot.Selection.self, from: data),
              (0...1_000_001).contains(value.page) else { return .init() }
        return value
    }
    @MainActor static func navigateRouters(filter: Bool) throws {
        guard let url = selectionURL, readRouters() != nil else { return }
        var selection = routerSelection()
        selection.advance(filter: filter)
        try JSONEncoder().encode(selection).write(to: url, options: [.atomic, .completeFileProtection])
        WidgetCenter.shared.reloadTimelines(ofKind: ZRoutersSnapshot.kind)
    }

    static func updateRouters(_ value: ZRoutersSnapshot?) throws {
        guard let file = routersURL else { throw CocoaError(.fileNoSuchFile) }
        if let value {
            try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtection])
        } else if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        if value == nil, let url = selectionURL { try? FileManager.default.removeItem(at: url) }
        WidgetCenter.shared.reloadTimelines(ofKind: ZRoutersSnapshot.kind)
    }

    static func readRouters() -> ZRoutersSnapshot? {
        guard let file = routersURL, let data = try? Data(contentsOf: file), data.count < 65536,
              let value = try? JSONDecoder().decode(ZRoutersSnapshot.self, from: data),
              value.fresh(at: Date()) else { return nil }
        return value
    }

    static var alertURL: URL? {
        container?.deletingLastPathComponent().appendingPathComponent("network-alerts-v1")
    }
    static var alertsEnabled: Bool {
        guard let url = alertURL else { return false }
        return (try? Data(contentsOf: url)) == Data([1])
    }
    static func setAlerts(_ on: Bool) throws {
        guard let url = alertURL else { throw CocoaError(.fileNoSuchFile) }
        try Data([on ? 1 : 0]).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func read() -> ZHSWidgetSnapshot? {
        guard let file = container, let bytes = try? Data(contentsOf: file), bytes.count < 4096 else { return nil }
        return try? JSONDecoder().decode(ZHSWidgetSnapshot.self, from: bytes)
    }

    static func publish(_ state: ZHSWidgetSnapshot) {
        guard let url = container else { return }
        let last = read()
        let changed = state.requiresReload(after: last)
        guard changed || state.updatedAt.timeIntervalSince(last?.updatedAt ?? .distantPast) >= 590 else { return }
        do {
            let data = try JSONEncoder().encode(state)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            if changed { WidgetCenter.shared.reloadTimelines(ofKind: kind) }
        } catch {
            // Widget availability and file protection never affect the tunnel.
        }
    }
}
#endif
