import Foundation

/// Explicit actions make two taps idempotent. A rendered widget never decides
/// which way to toggle: the host checks the live tunnel again before writing.
enum ZHSControlCommand: String, CaseIterable {
    case start, pause, resume, stop, connect, disconnect, refresh, routesPause, routesResume

    case listPause, listResume

    var changesList: Bool { self == .listPause || self == .listResume }
    var changesRoutes: Bool { self == .routesPause || self == .routesResume || changesList }

    enum Decision: Equatable { case apply, satisfied, unavailable }

    func decision(_ current: ZHSWidgetSnapshot, requested: Bool, remote: Bool) -> Decision {
        switch self {
        case .connect: return current.connected ? .satisfied : .apply
        case .disconnect: return current.connected ? .apply : .satisfied
        case .refresh: return .satisfied
        case .listPause, .listResume:
            guard current.connected, !current.usingExit, !remote, current.externalRoutes == true,
                  current.listToken != nil, let enabled = current.listEnabled else { return .unavailable }
            return enabled == (self == .listResume) ? .satisfied : .apply
        case .routesPause, .routesResume:
            guard current.connected, !current.usingExit, !remote,
                  let active = current.externalRoutes else { return .unavailable }
            return active == (self == .routesResume) ? .satisfied : .apply
        case .start, .resume, .pause, .stop: break
        }
        guard current.connected else { return .unavailable }
        switch self {
        case .start, .resume:
            guard !remote, !current.usingExit else { return .unavailable }
            if current.servingExit && requested { return .satisfied }
            guard !requested, !current.servingExit else { return .unavailable }
            if self == .resume { return current.pausedAt != nil ? .apply : .unavailable }
            return current.canStart == true && current.pausedAt == nil ? .apply : .unavailable
        case .pause:
            if current.pausedAt != nil && !requested { return .satisfied }
            return requested && current.servingExit && current.canPause ? .apply : .unavailable
        case .stop:
            return current.hasExitActivity || requested ? .apply : .satisfied
        default: return .unavailable
        }
    }

    /// Exit actions own only these three fields. LAN interface, binding,
    /// router prefixes and future settings stay exactly as the user saved them.
    func gatewayChange(_ previous: [String: Any]?, at now: Date = Date()) -> [String: Any]? {
        var settings = previous ?? ["enabled": false]
        switch self {
        case .pause:
            guard settings["exit"] as? Bool == true,
                  settings["independentExit"] as? Bool == true else { return nil }
            settings["exitPausedAt"] = now
        case .start, .resume, .stop:
            settings.removeValue(forKey: "exitPausedAt")
        default: return nil
        }
        let serving = self == .start || self == .resume
        settings["exit"] = serving
        settings["independentExit"] = serving
        return settings
    }

    /// The bridge may acknowledge a saved request before applying its routes.
    func confirmed(_ state: ZHSWidgetSnapshot, pauseDate: Date?, settled: Bool, listToken: String? = nil) -> Bool {
        guard state.connected && settled else { return false }
        switch self {
        case .start, .resume: return state.servingExit && !state.usingExit && state.pausedAt == nil
        case .pause:
            guard !state.servingExit, let paused = state.pausedAt, let pauseDate else { return false }
            return abs(paused.timeIntervalSince(pauseDate)) < 0.01
        case .listPause, .listResume:
            return !state.usingExit && state.externalRoutes == true && listToken != nil &&
                listToken == state.listToken && state.listEnabled == (self == .listResume)
        case .routesPause: return !state.usingExit && state.externalRoutes == false && (state.routeCount ?? 0) == 0
        case .routesResume: return !state.usingExit && state.externalRoutes == true
        case .stop: return !state.hasExitActivity
        default: return false
        }
    }
}

#if os(iOS)
import AppIntents
import SwiftUI
import WidgetKit

struct ZHSControlError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

@MainActor
private func executeControl(_ command: ZHSControlCommand) async throws {
    #if ZHS_WIDGET
    // LiveActivityIntent is dispatched in the host. A mis-signed extension
    // must not attempt to manage a VPN profile or use its own defaults.
    throw ZHSControlError("Откройте ZHeadscale и проверьте подпись виджета.")
    #else
    defer { WidgetCenter.shared.reloadTimelines(ofKind: ZHSWidgetStore.kind) }
    try await H2TVPNController.shared.runWidgetCommand(command)
    #endif
}

// Separate, non-discoverable zero-argument actions for the widget and the
// Live Activity. URL navigation remains non-mutating and still confirms in UI.

public struct ZHSStartIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Начать раздачу интернета"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.start)
        return .result()
    }
}

public struct ZHSPauseIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Приостановить раздачу интернета"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.pause)
        return .result()
    }
}

public struct ZHSResumeIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Продолжить раздачу интернета"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.resume)
        return .result()
    }
}

public struct ZHSStopIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Остановить раздачу интернета"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.stop)
        return .result()
    }
}

public struct ZHSConnectIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Включить VPN"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.connect)
        return .result()
    }
}

public struct ZHSDisconnectIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Отключить VPN"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.disconnect)
        return .result()
    }
}

public struct ZHSRefreshIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Обновить статус VPN"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.refresh)
        return .result()
    }
}

public struct ZHSRoutesPauseIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Приостановить приём внешних маршрутов"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.routesPause)
        return .result()
    }
}

public struct ZHSRoutesResumeIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Возобновить приём внешних маршрутов"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.routesResume)
        return .result()
    }
}

public struct ZHSListPauseIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Приостановить закреплённый список"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.listPause)
        return .result()
    }
}

public struct ZHSListResumeIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Возобновить закреплённый список"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try await executeControl(.listResume)
        return .result()
    }
}

public struct ZHSRouterFilterIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Все роутеры или только с предупреждениями"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try ZHSWidgetStore.navigateRouters(filter: true)
        return .result()
    }
}

public struct ZHSRouterNextIntent: LiveActivityIntent {
    public init() {}
    public static let title: LocalizedStringResource = "Следующая страница роутеров"
    public static let isDiscoverable = false
    @MainActor public func perform() async throws -> some IntentResult {
        try ZHSWidgetStore.navigateRouters(filter: false)
        return .result()
    }
}

#if !ZHS_WIDGET
// Keeping the actual intent conformances in the host is essential. The app
// never creates the buttons itself, so a release build can otherwise drop them.
enum ZHSControlCatalog {
    private static let actions: [any LiveActivityIntent] = [
        ZHSStartIntent(), ZHSPauseIntent(), ZHSResumeIntent(), ZHSStopIntent(),
        ZHSConnectIntent(), ZHSDisconnectIntent(), ZHSRefreshIntent(),
        ZHSRouterFilterIntent(), ZHSRouterNextIntent(), ZHSRoutesPauseIntent(), ZHSRoutesResumeIntent(),
        ZHSListPauseIntent(), ZHSListResumeIntent()
    ]
    static var expectedCount: Int { actions.count }

    static func packagedCount() -> Int {
        let root = Bundle.main
        guard let plugins = root.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil),
              let widget = items.first(where: { $0.lastPathComponent == "ZHeadscaleWidgets.appex" })
        else { return 0 }
        let manifests = [root.bundleURL, widget].compactMap { bundle -> Data? in
            let url = bundle.appendingPathComponent("Metadata.appintents/extract.actionsdata")
            return try? Data(contentsOf: url, options: .mappedIfSafe)
        }
        guard manifests.count == 2 else { return 0 }
        return count(in: manifests, checking: actions)
    }

    @inline(never)
    private static func count(in manifests: [Data], checking types: [any LiveActivityIntent]) -> Int {
        types.filter { action in
            let name = Data(String(describing: type(of: action)).utf8)
            return manifests.allSatisfy { $0.range(of: name) != nil }
        }.count
    }
}
#endif

#if ZHS_WIDGET
struct ZHSControlButton<Content: View>: View {
    private let command: ZHSControlCommand
    private let content: () -> Content

    init(_ command: ZHSControlCommand, @ViewBuilder label: @escaping () -> Content) {
        self.command = command
        self.content = label
    }

    @ViewBuilder var body: some View {
        switch command {
        case .start: Button(intent: ZHSStartIntent(), label: content)
        case .pause: Button(intent: ZHSPauseIntent(), label: content)
        case .resume: Button(intent: ZHSResumeIntent(), label: content)
        case .stop: Button(intent: ZHSStopIntent(), label: content)
        case .connect: Button(intent: ZHSConnectIntent(), label: content)
        case .disconnect: Button(intent: ZHSDisconnectIntent(), label: content)
        case .listPause: Button(intent: ZHSListPauseIntent(), label: content)
        case .listResume: Button(intent: ZHSListResumeIntent(), label: content)
        case .routesPause: Button(intent: ZHSRoutesPauseIntent(), label: content)
        case .routesResume: Button(intent: ZHSRoutesResumeIntent(), label: content)
        case .refresh: Button(intent: ZHSRefreshIntent(), label: content)
        }
    }
}
#endif
#endif
