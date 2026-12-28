import Foundation

// The app and the tunnel share the same parser. The wire format stays compatible
// with existing single-CIDR profiles. Only the tunnel can resolve automatic mode.
enum H2TWiFiRoutes {
    static let maximumCount = 64 // connected LAN selection, independent of public sites
    static let maximumIncoming = 1024

    private struct Prefix: Equatable {
        let base: UInt32
        let bits: Int

        init(base: UInt32, bits: Int) {
            self.base = base
            self.bits = bits
        }

        init?(_ text: String) {
            let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 1 || parts.count == 2 else { return nil }
            let width = parts.count == 2 ? String(parts[1]) : "32"
            guard let length = Int(width), (1...32).contains(length), String(length) == width else { return nil }
            let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4 else { return nil }
            var address: UInt32 = 0
            for part in octets {
                guard let value = UInt8(part), String(value) == String(part) else { return nil }
                address = (address << 8) | UInt32(value)
            }
            bits = length
            base = address & (UInt32.max << (32 - length))
        }

        func contains(_ other: Prefix) -> Bool {
            bits <= other.bits && (other.base & (UInt32.max << (32 - bits))) == base
        }

        func overlaps(_ other: Prefix) -> Bool { contains(other) || other.contains(self) }

        var text: String {
            [24, 16, 8, 0].map { String((base >> $0) & 255) }.joined(separator: ".") + "/\(bits)"
        }
    }

    private static let tailnet = Prefix("100.64.0.0/10")!
    private static let privateLAN = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"].compactMap(Prefix.init)

    static func isPrivateLAN(_ text: String) -> Bool {
        guard let prefix = Prefix(text), prefix.text == text else { return false }
        return privateLAN.contains { $0.contains(prefix) }
    }

    private static let nonPublic = ["192.0.0.0/24", "192.0.2.0/24", "192.31.196.0/24",
        "192.52.193.0/24", "192.88.99.0/24", "192.175.48.0/24", "198.18.0.0/15",
        "198.51.100.0/24", "203.0.113.0/24"].compactMap(Prefix.init)

    static func isPublicSite(_ text: String) -> Bool {
        guard let prefix = Prefix(text), prefix.bits >= 14, isLocalPrefix(text),
              !privateLAN.contains(where: { $0.overlaps(prefix) }) else { return false }
        return !nonPublic.contains { $0.overlaps(prefix) }
    }
    // Check an address against routes already committed by NetworkExtension.
    // A DNS match is evidence of prefix coverage only, not a transfer test.
    static func matchedExternal(_ host: String, in routes: [String]) -> String? {
        guard !host.contains("/"), let address = Prefix(host), address.text == host + "/32" else { return nil }
        return routes.first { isPublicSite($0) && Prefix($0)?.contains(address) == true }
    }

    private static let reserved = ["0.0.0.0/8", "127.0.0.0/8", "169.254.0.0/16",
                                   "224.0.0.0/4", "240.0.0.0/4"].compactMap(Prefix.init)

    static func isLocalPrefix(_ cidr: String) -> Bool {
        guard let prefix = Prefix(cidr), prefix.text == cidr, !prefix.overlaps(tailnet) else { return false }
        return !reserved.contains(where: { $0.overlaps(prefix) })
    }

    // A received prefix must never override a connected subnet or local JIT.
    static func incoming(_ prefixes: [String], excluding local: [String], jit: Bool) -> [String] {
        let blocked = local + (jit ? ["10.7.0.1/32", "10.7.1.1/32"] : [])
        let exclusions = blocked.compactMap(Prefix.init)
        return Set(prefixes.prefix(maximumIncoming).filter { item in
            guard let prefix = Prefix(item), isPrivateLAN(item) || isPublicSite(item) else { return false }
            return !exclusions.contains { prefix.overlaps($0) }
        }).sorted()
    }

    // The kernel needs the exact union only. Keep the original route grants
    // for the engine, status and diagnostics. Merge adjacent *siblings*, not
    // neighbours across a CIDR boundary, never fill holes or collapse LANs.
    static func networkCover(_ validated: [String]) -> [String] {
        let ordered = validated.compactMap(Prefix.init).sorted { lhs, rhs in
            lhs.base == rhs.base ? lhs.bits < rhs.bits : lhs.base < rhs.base
        }
        var result = [Prefix]()
        for var next in ordered {
            if result.last?.contains(next) == true { continue }
            while let prev = result.last, prev.bits == next.bits, next.bits > 14 {
                let step = UInt32(1) << (32 - next.bits)
                guard (prev.base ^ next.base) == step,
                      !privateLAN.contains(where: { $0.contains(next) || $0.contains(prev) }) else { break }
                result.removeLast()
                next = Prefix(base: prev.base, bits: prev.bits - 1)
            }
            result.append(next)
        }
        return result.map(\.text).sorted()
    }

    // A missing snapshot from the engine is not an authoritative empty network.
    // Always drop routes that conflict with a locally connected interface.
    static func reconcile(enabled: Bool, confirmed: [String]?, installed: [String],
                          excluding local: [String], jit: Bool) -> [String] {
        guard enabled else { return [] }
        return incoming(confirmed ?? installed, excluding: local, jit: jit)
    }

    static func overlaps(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = Prefix(lhs), let b = Prefix(rhs) else { return false }
        return a.overlaps(b)
    }

    static func normalized(_ input: String, within localSubnet: String? = nil) -> String? {
        let local = localSubnet.flatMap { Prefix($0) }
        guard localSubnet == nil || local != nil else { return nil }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        let values = text.split(separator: ",", omittingEmptySubsequences: false)
        guard values.count <= maximumCount else { return nil }
        var prefixes = [Prefix]()
        for value in values {
            guard let prefix = Prefix(value.trimmingCharacters(in: .whitespacesAndNewlines)),
                  !prefix.overlaps(tailnet), local?.contains(prefix) != false else { return nil }
            if prefixes.contains(prefix) { continue }
            guard !prefixes.contains(where: { $0.overlaps(prefix) }) else { return nil }
            prefixes.append(prefix)
        }
        return prefixes.map(\.text).joined(separator: ",")
    }

    static func advertised(_ input: String, on localSubnet: String) -> String? {
        let automatic = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return normalized(automatic ? localSubnet : input, within: localSubnet)
    }
}

// Captured by the extension, never inferred from a host-supplied address.
// A wired connection has no SSID. Its opaque binding lasts for one attachment.
struct H2TLocalNetwork: Codable, Equatable, Identifiable {
    let kind: String
    let interface: String
    let ssid: String
    let subnet: String
    let binding: String

    var id: String { "\(kind)|\(interface)|\(subnet)|\(binding)|\(ssid)" }
    var title: String {
        kind == "ethernet" ? "Ethernet · \(interface)" : (ssid.isEmpty ? "Wi-Fi · \(interface)" : ssid)
    }
    var temporaryWiFi: Bool { kind == "wifi" && ssid.isEmpty && !binding.isEmpty }
    var canShare: Bool {
        guard !interface.isEmpty, H2TWiFiRoutes.isLocalPrefix(subnet) else { return false }
        switch kind {
        case "wifi": return !ssid.isEmpty || temporaryWiFi
        case "ethernet": return !binding.isEmpty
        default: return false
        }
    }
}

// The old "all" setting is explicit. Never treat a missing source as "all".
struct H2TReceivePolicy: Equatable {
    var legacyAll = false
    var lan = false
    var sourceIDs: [String] = []
    var ownerID = ""
    var siteKeys: [String: [String]] = [:]
    var standby: [String: String] = [:]
    var monitoredIDs: Set<String> { Set(sourceIDs).union(standby.values) }
    var readers: [String] = []

    var usesExternal: Bool { !sourceIDs.isEmpty && !ownerID.isEmpty && !sourceIDs.contains(ownerID) && !sourceIDs.contains("") && sourceIDs.count <= 64 }
    var enabled: Bool { legacyAll || lan || usesExternal }

    func catalogStatus(_ reply: [String: Any], roots: Int, verified: Bool) -> String {
        guard usesExternal && !siteKeys.isEmpty else { return "" }
        guard verified else { return "Проверьте источник списков и подключение к сети." }
        var lines = [String]()
        let missing = reply["siteMissing"] as? Int ?? 0
        let unavailable = reply["siteUnavailable"] as? Int ?? 0
        if let n = reply["siteFallback"] as? Int, n > 0 { lines.append("Списков через резерв: \(n)") }
        if roots > 0 { lines.append("Зон DNS с поддоменами: \(roots)") }
        if unavailable > 0 { lines.append("Недоступно источников: \(unavailable). Проверьте доступ к спискам.") }
        if missing > 0 { lines.append("Не найдено списков: \(missing). Проверьте выбор на источнике.") }
        if let n = reply["siteConflicts"] as? Int, n > 0 {
            lines.append("Совпадающих доменов: \(n). Для каждого оставьте один список.")
        }
        if reply["siteLimited"] as? Bool == true { lines.append("DNS списков приостановлен. Оставьте до 1024 имён.") }
        return lines.joined(separator: " · ")
    }

    func routes(confirmed: [String]?, installed: [String], local: [String], jit: Bool) -> [String] {
        guard enabled else { return [] }
        if legacyAll {
            return H2TWiFiRoutes.reconcile(enabled: true, confirmed: confirmed, installed: installed,
                                            excluding: local, jit: jit).filter { cidr in
                H2TWiFiRoutes.isPrivateLAN(cidr) || (Int(cidr.split(separator: "/").last ?? "") ?? 0) >= 24
            }
        }
        // Unknown status can retain LANs, never the previous source's sites.
        return H2TWiFiRoutes.incoming(confirmed ?? installed, excluding: local, jit: jit).filter { cidr in
            if H2TWiFiRoutes.isPrivateLAN(cidr) { return lan }
            return usesExternal && confirmed != nil && H2TWiFiRoutes.isPublicSite(cidr)
        }
    }
}

// Only the opaque ID and the effective state are sent to the widget.
struct H2TListPin: Equatable {
    let source: String
    let key: String
    let token: String
    var paused: Bool

    init(source: String, key: String) {
        self.source = source
        self.key = key
        token = UUID().uuidString
        paused = false
    }

    init?(row: [String: [String]]) {
        guard let fields = row["widgetList"], fields.count == 4,
              !fields[0].isEmpty, !fields[1].isEmpty, UUID(uuidString: fields[2]) != nil,
              fields[3] == "0" || fields[3] == "1",
              row["peers"]?.contains(fields[0]) == true,
              row["lists." + fields[0]]?.contains(fields[1]) == true else { return nil }
        source = fields[0]
        key = fields[1]
        token = fields[2]
        paused = fields[3] == "1"
    }

    var stored: [String] { [source, key, token, paused ? "1" : "0"] }
}

struct H2TVPNPreferences: Codable, Equatable {
    static let configurationKey = "zheadscalePreferences"
    static let messageAction = "applyPreferences"

    struct WiFiGateway: Codable, Equatable {
        let enabled: Bool
        let ssid: String
        let subnet: String
        let exit: Bool
        let kind: String?
        let interface: String?
        let localSubnet: String?
        let binding: String?
        let independentExit: Bool?
        let exitPausedAt: Date?
        let acceptRoutes: Bool?
        let acceptLAN: Bool?
        let routeSources: [String: [String: [String]]]?
        let sharePublic: Bool?
        let publicRoutes: String?
        let siteLists: [String: [String]]?

        init(_ value: [String: Any]) {
            enabled = value["enabled"] as? Bool ?? false
            ssid = value["ssid"] as? String ?? ""
            subnet = value["subnet"] as? String ?? ""
            exit = value["exit"] as? Bool ?? false
            kind = value["kind"] as? String
            interface = value["interface"] as? String
            localSubnet = value["localSubnet"] as? String
            binding = value["binding"] as? String
            independentExit = value["independentExit"] as? Bool
            acceptRoutes = value["acceptRoutes"] as? Bool
            acceptLAN = value["acceptLAN"] as? Bool
            routeSources = value["routeSources"] as? [String: [String: [String]]]
            sharePublic = value["sharePublic"] as? Bool
            publicRoutes = value["publicRoutes"] as? String
            siteLists = value["siteLists"] as? [String: [String]]
            exitPausedAt = exit ? nil : value["exitPausedAt"] as? Date
        }

        var stored: [String: Any] {
            var data: [String: Any] = ["enabled": enabled, "ssid": ssid, "subnet": subnet, "exit": exit]
            if let kind { data["kind"] = kind }
            if let interface { data["interface"] = interface }
            if let localSubnet { data["localSubnet"] = localSubnet }
            if let binding { data["binding"] = binding }
            if let independentExit { data["independentExit"] = independentExit }
            if let acceptRoutes { data["acceptRoutes"] = acceptRoutes }
            if let acceptLAN { data["acceptLAN"] = acceptLAN }
            if let routeSources { data["routeSources"] = routeSources }
            if let sharePublic { data["sharePublic"] = sharePublic }
            if let publicRoutes { data["publicRoutes"] = publicRoutes }
            if let siteLists { data["siteLists"] = siteLists }
            if let exitPausedAt { data["exitPausedAt"] = exitPausedAt }
            return data
        }

        // Preserve the saved list selections, readers and standbys. A pause
        // changes only incoming sites for this exact server and profile.
        func siteReception(scope: String?) -> Bool? {
            guard let scope, let source = routeSources?[scope],
                  receivePolicy(scope: scope, includePaused: true).usesExternal else { return nil }
            return source["paused"] == nil
        }

        static func changingReception(_ values: [String: Any], scope: String, enabled: Bool) -> [String: Any]? {
            let previous = WiFiGateway(values)
            guard !scope.isEmpty, let old = previous.siteReception(scope: scope), old != enabled,
                  var entries = previous.routeSources, var row = entries[scope],
                  row["paused"] == nil || row["paused"] == ["1"] else { return nil }
            if enabled { row.removeValue(forKey: "paused") }
            else { row["paused"] = ["1"] }
            entries[scope] = row
            var next = values
            next["routeSources"] = entries
            return next
        }

        func listPin(scope: String?) -> H2TListPin? {
            guard let scope, let row = routeSources?[scope] else { return nil }
            return H2TListPin(row: row)
        }

        static func changingList(_ values: [String: Any], scope: String, token: String, enabled: Bool) -> [String: Any]? {
            let previous = WiFiGateway(values)
            guard !scope.isEmpty, previous.siteReception(scope: scope) == true,
                  var entries = previous.routeSources, var row = entries[scope],
                  var pin = H2TListPin(row: row), pin.token == token, pin.paused == enabled else { return nil }
            pin.paused = !enabled
            row["widgetList"] = pin.stored
            entries[scope] = row
            var next = values
            next["routeSources"] = entries
            return next
        }

        func receivePolicy(scope: String?, includePaused: Bool = false) -> H2TReceivePolicy {
            let source = scope.flatMap { routeSources?[$0] }
            if acceptRoutes == true && acceptLAN == nil && routeSources == nil {
                return H2TReceivePolicy(legacyAll: true)
            }
            var ids = !includePaused && source?["paused"] != nil ? [] : (source?["peers"] ?? [])
            var selections = [String: [String]]()
            var standby = [String: String]()
            for id in ids {
                if let keys = source?["lists." + id] {
                    selections[id] = keys
                    if let alternate = source?["standby." + id]?.first,
                       !alternate.isEmpty, !ids.contains(alternate) { standby[id] = alternate }
                }
            }
            if !includePaused, let pin = listPin(scope: scope), pin.paused, let keys = selections[pin.source] {
                let active = keys.filter { $0 != pin.key }
                if active.isEmpty {
                    // Keeping a source without a list filter would grant all
                    // its routes. Withdraw it and its standby for this pause.
                    ids.removeAll { $0 == pin.source }
                    selections.removeValue(forKey: pin.source)
                    standby.removeValue(forKey: pin.source)
                } else {
                    selections[pin.source] = active
                }
            }
            return H2TReceivePolicy(lan: acceptLAN == true, sourceIDs: ids,
                                    ownerID: source?["owner"]?.first ?? "",
                                    siteKeys: selections, standby: standby, readers: source?["readers"] ?? [])
        }

        // Changing a selected address or the receive flag must not pause a
        // LAN share or a separately advertised exit, even during DNS refresh.
        func sameLocalAndExit(as other: Self) -> Bool {
            enabled == other.enabled && ssid == other.ssid && subnet == other.subnet &&
            exit == other.exit && kind == other.kind && interface == other.interface &&
            localSubnet == other.localSubnet && binding == other.binding &&
            independentExit == other.independentExit && exitPausedAt == other.exitPausedAt
        }

        func selectedNetwork(in available: [H2TLocalNetwork]) -> H2TLocalNetwork? {
            guard enabled else { return nil }
            let matches = available.filter { network in
                guard network.canShare else { return false }
                if let kind {
                    guard kind == network.kind, interface == network.interface,
                          localSubnet == network.subnet else { return false }
                    if kind == "ethernet" { return binding == network.binding }
                    if network.temporaryWiFi { return ssid.isEmpty && binding == network.binding }
                } else if interface != nil || localSubnet != nil || binding != nil {
                    return false
                }
                // Old profiles were limited to the configured Wi-Fi name.
                return !ssid.isEmpty && network.kind == "wifi" && network.ssid == ssid
            }
            guard matches.count == 1, let chosen = matches.first else { return nil }
            // A normal forwarding socket cannot safely disambiguate overlapping adapters.
            guard !available.contains(where: {
                $0.interface != chosen.interface && H2TWiFiRoutes.overlaps($0.subnet, chosen.subnet)
            }) else { return nil }
            return chosen
        }

        func providesExit(sharingLAN: Bool) -> Bool {
            // In 0.7.0 disabling Wi-Fi sharing retained a dormant exit flag.
            // Only an explicit independent setting may activate it without that LAN.
            exit && (independentExit == true || (enabled && sharingLAN))
        }
    }

    let profiles: H2TProfileDocument
    let wifiGateway: WiFiGateway?
    let localJITEnabled: Bool

    init(from defaults: UserDefaults) throws {
        profiles = try H2TProfileDocument.load(from: defaults)
        wifiGateway = defaults.dictionary(forKey: "wifiGatewaySettings").map(WiFiGateway.init)
        localJITEnabled = defaults.bool(forKey: "localJITEnabled")
    }

    func encode() throws -> Data {
        try PropertyListEncoder().encode(self)
    }

    func install(in defaults: UserDefaults) throws {
        // Keep the host's revision so the applied-route status can be matched to the edit.
        // The extension owns override expiration and keeps that record across restarts.
        try profiles.validate()
        defaults.set(try JSONEncoder().encode(profiles), forKey: H2TProfileDocument.key)
        defaults.set(wifiGateway?.stored, forKey: "wifiGatewaySettings")
        defaults.set(localJITEnabled, forKey: "localJITEnabled")
    }
}

enum H2TGatewayPhase: String, Codable {
    case disabled, waiting, applying, advertising, exit, invalid, failed
}

struct H2TVPNRuntime: Codable {
    static let messageAction = "tunnelRuntime"

    let server: String
    let phase: String
    let error: String
    let ip: String
    let exitPausedAt: Date?
    let registrationURL: String
    let networkSSID: String
    let localWiFiSubnet: String?
    let localNetworks: [H2TLocalNetwork]?
    let advertisedSubnet: String?
    let gatewayStatus: String
    let gatewayPhase: H2TGatewayPhase?
    let gatewaySettled: Bool?
    let installedExternal: [String]?
    let routeScope: String?
    let externalRoutes: Bool?
    let listToken: String?
    let listEnabled: Bool?
    let exitStartedAt: Date?
    let profileName: String
    let profileReason: String
    let profileStatus: String
    let profileNetwork: String
    let requestedRevision: String?
    let appliedRevision: String
    let expiredOverrideID: String?
    let profileExitUnavailable: Bool
    let exitID: String
    let fullTunnel: Bool
    let localJITActive: Bool
    let received: Int64
    let sent: Int64
    let recoveryEpoch: String
    let recoveryStatus: String
    let recoveryLastCheck: String
    let networkWarning: Bool?
    let incidentCount: Int?
    let lastIncidentSeconds: Int?
    let recoveryEvents: [String]
    let recoveryCheckedAt: Date?
    let recoveryNextCheck: Date?
    let recoveryLastSuccess: Date?
    let recoveryExitUnavailable: Bool

    init(from defaults: UserDefaults, server: String, registrationURL: String,
         localWiFiSubnet: String? = nil, localNetworks: [H2TLocalNetwork] = [], gatewaySettled: Bool? = nil,
         incoming: [String]? = nil, routeScope: String? = nil, externalRoutes: Bool? = nil,
         listPin: H2TListPin? = nil, traffic: (received: Int64, sent: Int64)? = nil) {
        self.routeScope = routeScope
        self.externalRoutes = externalRoutes
        listToken = listPin?.token
        listEnabled = listPin.map { !$0.paused }
        installedExternal = incoming.map { Array($0.prefix(H2TWiFiRoutes.maximumIncoming).filter(H2TWiFiRoutes.isPublicSite)) }
        self.gatewaySettled = gatewaySettled
        self.server = server
        self.registrationURL = registrationURL
        self.localWiFiSubnet = localWiFiSubnet
        self.localNetworks = localNetworks
        advertisedSubnet = defaults.string(forKey: "advertisedSubnet") ?? ""
        phase = defaults.string(forKey: "tunnelState") ?? ""
        exitPausedAt = defaults.dictionary(forKey: "wifiGatewaySettings")?["exitPausedAt"] as? Date
        error = defaults.string(forKey: "tunnelError") ?? ""
        ip = defaults.string(forKey: "tunnelIP") ?? ""
        networkSSID = defaults.string(forKey: "networkSSID") ?? ""
        gatewayStatus = defaults.string(forKey: "wifiGatewayStatus") ?? "Выключено"
        exitStartedAt = defaults.object(forKey: "exitStartedAt") as? Date
        gatewayPhase = defaults.string(forKey: "wifiGatewayPhase").flatMap(H2TGatewayPhase.init(rawValue:))
        profileName = defaults.string(forKey: "profileAppliedName") ?? ""
        profileReason = defaults.string(forKey: "profileAppliedReason") ?? ""
        profileStatus = defaults.string(forKey: "profileStatus") ?? ""
        profileNetwork = defaults.string(forKey: "profileNetworkKey") ?? ""
        requestedRevision = defaults.string(forKey: "profileRequestedRevision")
        appliedRevision = defaults.string(forKey: "profileAppliedRevision") ?? ""
        expiredOverrideID = defaults.string(forKey: H2TProfileDocument.expiredOverrideKey)
        profileExitUnavailable = defaults.bool(forKey: "profileExitUnavailable")
        exitID = defaults.string(forKey: "activeExitNodeID") ?? ""
        fullTunnel = defaults.bool(forKey: "fullTunnel")
        localJITActive = defaults.bool(forKey: "localJITActive")
        received = traffic?.received ?? 0
        sent = traffic?.sent ?? 0
        recoveryEpoch = defaults.string(forKey: "recoveryEpoch") ?? ""
        recoveryStatus = defaults.string(forKey: "recoveryStatus") ?? ""
        recoveryLastCheck = defaults.string(forKey: "recoveryLastCheck") ?? ""
        networkWarning = defaults.bool(forKey: "networkWarning")
        incidentCount = defaults.integer(forKey: "incidentCount")
        lastIncidentSeconds = defaults.object(forKey: "lastIncidentSeconds") as? Int
        recoveryEvents = defaults.stringArray(forKey: "recoveryEvents") ?? []
        recoveryCheckedAt = defaults.object(forKey: "recoveryCheckedAt") as? Date
        recoveryNextCheck = defaults.object(forKey: "recoveryNextCheck") as? Date
        recoveryLastSuccess = defaults.object(forKey: "recoveryLastSuccess") as? Date
        recoveryExitUnavailable = defaults.bool(forKey: "recoveryExitUnavailable")
    }
}

// A manual refresh must not be completed by a periodic poll on the old manager.
struct H2TRetryProgress {
    var loadedProfile = false
    var receivedRuntime = false
    var receivedDevices = false
    var mayFetchRuntime: Bool { loadedProfile && !receivedRuntime }
    var mayFetchDevices: Bool { loadedProfile && !receivedDevices }
    var finished: Bool { loadedProfile && receivedRuntime && receivedDevices }
}
