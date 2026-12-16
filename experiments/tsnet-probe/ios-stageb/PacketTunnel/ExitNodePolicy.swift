// Pure policy selection shared by the tunnel and its executable tests.
enum H2TExitNodePolicy {
    // nil means an exit node is wanted but none is available; retain current routes.
    static func selectedID(mode: String, ssid: String?, allowedSSIDs: [String],
                           preferredID: String, currentID: String, availableIDs: [String]) -> String? {
        let enabled = mode == "on" || (mode == "automatic" && ssid.map { allowedSSIDs.contains($0) } == true)
        guard enabled else { return "" }
        if availableIDs.contains(preferredID) { return preferredID }
        if availableIDs.contains(currentID) { return currentID }
        return availableIDs.first
    }
}

import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum H2TProfileMatch: String, CaseIterable, Codable { case wifi, otherWiFi, cellular, fallback }

struct H2TProfileRoute: Codable, Equatable {
    // nil = split, empty = any exit, nonempty = stable exit-node ID.
    var exitID: String? = nil
    var allowLAN = false
    var networkDNS = false
    var legacyFallback = false

    func selectedExit(current: String, available: [String], online: [String]) -> String? {
        guard let exitID else { return "" }
        if legacyFallback {
            return H2TExitNodePolicy.selectedID(mode: "on", ssid: nil, allowedSSIDs: [],
                preferredID: exitID, currentID: current, availableIDs: available)
        }
        if !exitID.isEmpty { return online.contains(exitID) ? exitID : nil }
        if online.contains(current) { return current }
        return online.first
    }
}

struct H2TNetworkProfile: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var name: String
    var match: H2TProfileMatch = .wifi
    var ssids: [String] = []
    var route = H2TProfileRoute()
}

struct H2TRouteOverride: Identifiable, Codable, Equatable {
    var id = UUID().uuidString
    var route: H2TProfileRoute
    var networkKey: String?
    var profileName: String? = nil
    var profileID: String? = nil
}

enum H2TProfileNetwork: Equatable {
    case wifi(String?), cellular, other

    var key: String {
        switch self {
        case .wifi(let ssid): return ssid.map { "wifi:" + $0 } ?? "unknown-wifi"
        case .cellular: return "cellular"
        case .other: return "other"
        }
    }
}

struct H2TProfileSelection: Equatable {
    var name: String
    var reason: String
    var route: H2TProfileRoute
}

struct H2TProfileDocument: Codable, Equatable {
    var version = 1
    var revision = UUID()
    var profiles: [H2TNetworkProfile]
    var override: H2TRouteOverride?
    static let key = "networkProfiles.v1"
    static let expiredOverrideKey = "expiredProfileOverrideID"

    private struct Invalid: LocalizedError {
        let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    func validate() throws {
        guard version == 1 else { throw Invalid("Версия профилей не поддерживается.") }
        guard profiles.filter({ $0.match == .fallback }).count == 1 else {
            throw Invalid("Оставьте один профиль по умолчанию.")
        }
        guard Set(profiles.map(\.id)).count == profiles.count else { throw Invalid("Идентификатор профиля уже используется.") }
        for match in [H2TProfileMatch.otherWiFi, .cellular] {
            guard profiles.filter({ $0.match == match }).count <= 1 else {
                throw Invalid("Для этого типа сети можно выбрать один профиль.")
            }
        }
        var seen = Set<String>()
        for profile in profiles {
            guard !profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Invalid("Укажите название профиля.")
            }
            if profile.match == .wifi {
                guard !profile.ssids.isEmpty else { throw Invalid("Добавьте хотя бы одну сеть Wi-Fi.") }
                for ssid in profile.ssids {
                    guard !ssid.isEmpty, ssid.utf8.count <= 32 else { throw Invalid("Имя Wi-Fi должно занимать от 1 до 32 байт.") }
                    guard seen.insert(ssid).inserted else { throw Invalid("Каждой сети Wi-Fi соответствует один профиль.") }
                }
            }
        }
    }

    func selection(for network: H2TProfileNetwork) -> H2TProfileSelection {
        if let override, override.networkKey == nil || override.networkKey == network.key {
            return .init(name: override.profileName ?? (override.networkKey == nil ? "Выбранный маршрут" : "Временный маршрут"),
                         reason: override.networkKey == nil ? "До включения профилей по сети" : "До смены сети",
                         route: override.route)
        }
        let reason: String
        switch network {
        case .wifi(let ssid): reason = ssid ?? "Имя Wi-Fi недоступно"
        case .cellular: reason = "Мобильная сеть"
        case .other: reason = "Другая сеть"
        }
        // Validation guarantees exactly one fallback.
        let profile = profiles[profileIndex(for: network)!]
        return .init(name: profile.name, reason: reason, route: profile.route)
    }

    // Display names may be duplicated or renamed. A manual selection of a
    // named profile keeps its ID. A standalone override has its own lifetime.
    func routeSourceKey(server: String, network: H2TProfileNetwork) -> String? {
        guard !server.isEmpty else { return nil }
        let scope: String
        if let item = override, item.networkKey == nil || item.networkKey == network.key ||
            (network == .wifi(nil) && item.networkKey?.hasPrefix("wifi:") == true) {
            if let id = item.profileID, profiles.contains(where: { $0.id == id }) {
                scope = "profile:" + id
            } else {
                scope = "override:" + item.id
            }
        } else {
            guard let index = profileIndex(for: network) else { return nil }
            scope = "profile:" + profiles[index].id
        }
        return server + "|" + scope
    }

    // Change only the rule that selected the route, preserving its lifetime.
    mutating func setNetworkDNS(_ useNetwork: Bool, for network: H2TProfileNetwork) throws {
        try validate()
        if let active = override, active.networkKey == nil || active.networkKey == network.key ||
            (network == .wifi(nil) && active.networkKey?.hasPrefix("wifi:") == true) {
            guard active.route.exitID == nil else { throw Invalid("Сначала отключите Exit Node.") }
            override?.route.networkDNS = useNetwork
            return
        }
        guard let index = profileIndex(for: network), profiles[index].route.exitID == nil else {
            throw Invalid("Проверьте активный профиль сети.")
        }
        profiles[index].route.networkDNS = useNetwork
    }

    private func profileIndex(for network: H2TProfileNetwork) -> Int? {
        switch network {
        case .wifi(let name):
            if let name, let specific = profiles.firstIndex(where: { $0.match == .wifi && $0.ssids.contains(name) }) {
                return specific
            }
            if let other = profiles.firstIndex(where: { $0.match == .otherWiFi }) { return other }
        case .cellular:
            if let mobile = profiles.firstIndex(where: { $0.match == .cellular }) { return mobile }
        case .other:
            break
        }
        return profiles.firstIndex { $0.match == .fallback }
    }

    private static func migrate(_ defaults: UserDefaults) -> Self {
        let lan = defaults.bool(forKey: "allowLocalNetwork")
        let dns = defaults.bool(forKey: "useNetworkDNSInSplitTunnel")
        let split = H2TProfileRoute(allowLAN: lan, networkDNS: dns)
        let exit = H2TProfileRoute(exitID: defaults.string(forKey: "preferredExitNodeID") ?? "",
                                   allowLAN: lan, networkDNS: dns, legacyFallback: true)
        var rules = [H2TNetworkProfile(id: "default", name: "По умолчанию", match: .fallback, route: split),
                     H2TNetworkProfile(id: "mobile", name: "Мобильная сеть", match: .cellular, route: split)]
        // Preserve literal SSIDs; remove only impossible/duplicate legacy entries.
        var seen = Set<String>()
        let names = (defaults.stringArray(forKey: "exitPolicySSIDs") ?? [])
            .filter { !$0.isEmpty && $0.utf8.count <= 32 && seen.insert($0).inserted }
        if !names.isEmpty {
            rules.insert(.init(id: "wifi", name: "Выбранный Wi-Fi",
                               match: .wifi, ssids: names, route: exit), at: 0)
        }
        var doc = Self(profiles: rules)
        switch defaults.string(forKey: "exitPolicyMode") {
        case "on": doc.override = .init(route: exit, networkKey: nil)
        case "off": doc.override = .init(route: split, networkKey: nil)
        default: break
        }
        return doc
    }

    private static func decode(_ data: Data, from defaults: UserDefaults) throws -> Self {
        var doc = try JSONDecoder().decode(Self.self, from: data)
        try doc.validate()
        if let item = doc.override, defaults.string(forKey: expiredOverrideKey) == item.id { doc.override = nil }
        return doc
    }

    // Serialize profile writes within the current sandbox, including App Intents.
    private static func withWriter<T>(_ operation: () throws -> T) throws -> T {
        let fm = FileManager.default
        #if os(iOS)
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        #else
        let base = fm.temporaryDirectory
        #endif
        let fd = open(base.appendingPathComponent(".h2t-profiles.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw Invalid("Не удалось открыть хранилище профилей.") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw Invalid("Хранилище профилей занято. Повторите попытку.") }
        return try operation()
    }

    static func load(from defaults: UserDefaults, initial: (() -> Self)? = nil) throws -> Self {
        if let data = defaults.data(forKey: key) { return try decode(data, from: defaults) }
        return try withWriter {
            defaults.synchronize()
            if let data = defaults.data(forKey: key) { return try decode(data, from: defaults) }
            let doc = initial?() ?? migrate(defaults)
            try doc.validate()
            defaults.set(try JSONEncoder().encode(doc), forKey: key)
            defaults.synchronize()
            return doc
        }
    }

    mutating func save(to defaults: UserDefaults) throws {
        try validate()
        try Self.withWriter {
            defaults.synchronize()
            if let data = defaults.data(forKey: Self.key) {
                guard try Self.decode(data, from: defaults).revision == revision else {
                    throw Invalid("Профиль изменился. Откройте его заново.")
                }
            }
            var updated = self
            updated.revision = UUID()
            if let item = updated.override, defaults.string(forKey: Self.expiredOverrideKey) == item.id { updated.override = nil }
            defaults.set(try JSONEncoder().encode(updated), forKey: Self.key)
            defaults.synchronize()
            self = updated
        }
    }
}
