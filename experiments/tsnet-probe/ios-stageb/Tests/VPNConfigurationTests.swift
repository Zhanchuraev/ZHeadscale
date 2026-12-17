import Foundation

@main
struct VPNConfigurationTests {
    static func main() throws {
        for runtimeFirst in [true, false] {
            var retry = H2TRetryProgress()
            precondition(!retry.mayFetchRuntime && !retry.mayFetchDevices && !retry.finished)
            retry.loadedProfile = true
            precondition(retry.mayFetchRuntime && retry.mayFetchDevices && !retry.finished)
            retry.receivedRuntime = runtimeFirst
            retry.receivedDevices = !runtimeFirst
            precondition(!retry.finished && retry.mayFetchRuntime != retry.mayFetchDevices)
            retry.receivedRuntime = true
            retry.receivedDevices = true
            precondition(retry.finished && !retry.mayFetchRuntime && !retry.mayFetchDevices)
        }
        print("Manual retry waits for fresh manager, VPN runtime and peer status in either order")
        let lan = "192.168.10.0/24"
        let selection = "192.168.10.7, 192.168.10.75/26,192.168.10.7/32"
        let normalized = "192.168.10.7/32,192.168.10.64/26"
        precondition(H2TWiFiRoutes.normalized("") == "")
        precondition(H2TWiFiRoutes.advertised("", on: lan) == lan)
        precondition(H2TWiFiRoutes.advertised("192.168.10.50/24", on: lan) == lan)
        precondition(H2TWiFiRoutes.normalized(selection) == normalized)
        precondition(H2TWiFiRoutes.advertised(selection, on: lan) == normalized)
        precondition(H2TWiFiRoutes.advertised(selection, on: "192.168.11.0/24") == nil)
        precondition(H2TWiFiRoutes.advertised("", on: "100.64.0.0/16") == nil)
        precondition(H2TWiFiRoutes.advertised("", on: "0.0.0.0/0") == nil)
        precondition(H2TWiFiRoutes.advertised("192.168.10.1", on: "") == nil)
        for invalid in ["192.168.10.7,192.168.11.20", "192.168.10.0/23", "192.168.10.7,192.168.10.0/25",
                        "192.168.10.7,", "192.168.10.8,,192.168.10.7", "192.168.10.1/33", "192.168.10.1/01",
                        "192.168.10.000", "192.168.10.256", "192.168.10.7,::1/128", "192.168.10.7,100.64.0.1"] {
            precondition(H2TWiFiRoutes.advertised(invalid, on: lan) == nil)
        }
        let limit = (1...H2TWiFiRoutes.maximumCount).map { "192.168.10.\($0)" }.joined(separator: ",")
        precondition(H2TWiFiRoutes.advertised(limit, on: lan) != nil)
        precondition(H2TWiFiRoutes.advertised(limit + ",192.168.10.77", on: lan) == nil)
        print("Wi-Fi automatic subnet, multiple host/CIDR selection and scope checks passed")

        let wifi = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "Home", subnet: lan, binding: "")
        let ethernet = H2TLocalNetwork(kind: "ethernet", interface: "en4", ssid: "",
                                       subnet: "10.55.0.0/24", binding: "attachment-a")
        let unknown = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "", subnet: lan, binding: "")
        let foreign = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "Cafe", subnet: lan, binding: "")
        let renumbered = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "Home",
                                         subnet: "192.168.11.0/24", binding: "")
        let reattached = H2TLocalNetwork(kind: "ethernet", interface: "en4", ssid: "",
                                          subnet: ethernet.subnet, binding: "attachment-b")
        let overlap = H2TLocalNetwork(kind: "ethernet", interface: "en4", ssid: "",
                                      subnet: "192.168.10.0/25", binding: "attachment-a")
        for excluded in ["0.0.0.0/0", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                         "224.0.0.0/4", "255.255.255.255/32", "192.168.10.99/24"] {
            precondition(!H2TWiFiRoutes.isLocalPrefix(excluded))
        }
        precondition(wifi.canShare && ethernet.canShare && !unknown.canShare)
        precondition(wifi.id != foreign.id && ethernet.id != reattached.id)
        let once = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "", subnet: lan, binding: "a")
        let later = H2TLocalNetwork(kind: "wifi", interface: "en0", ssid: "", subnet: lan, binding: "b")
        let oneShot = H2TVPNPreferences.WiFiGateway([
            "enabled": true, "kind": "wifi", "ssid": "", "interface": "en0",
            "localSubnet": lan, "binding": once.binding, "subnet": "192.168.10.7/32"
        ])
        precondition(once.canShare && oneShot.selectedNetwork(in: [once]) == once)
        precondition(oneShot.selectedNetwork(in: [later]) == nil)
        precondition(oneShot.selectedNetwork(in: [wifi]) == nil)
        precondition(oneShot.selectedNetwork(in: [unknown]) == nil)
        precondition(H2TVPNPreferences.WiFiGateway(["enabled": true, "ssid": ""]).selectedNetwork(in: [once]) == nil)
        print("Temporary Wi-Fi confirmation expires across attachments and cannot match a named network")
        let wifiPrefs = H2TVPNPreferences.WiFiGateway([
            "enabled": true, "interface": "en0", "kind": "wifi", "ssid": "Home",
            "localSubnet": lan, "subnet": normalized, "exit": false
        ])
        precondition(wifiPrefs.selectedNetwork(in: [ethernet, wifi]) == wifi)
        precondition(wifiPrefs.selectedNetwork(in: [unknown]) == nil)
        precondition(wifiPrefs.selectedNetwork(in: [foreign]) == nil)
        precondition(wifiPrefs.selectedNetwork(in: [renumbered]) == nil)
        precondition(wifiPrefs.selectedNetwork(in: [wifi, overlap]) == nil)
        let wiredPrefs = H2TVPNPreferences.WiFiGateway([
            "enabled": true, "kind": "ethernet", "interface": ethernet.interface,
            "localSubnet": ethernet.subnet, "binding": ethernet.binding,
            "subnet": "10.55.0.7/32", "exit": true, "independentExit": true
        ])
        precondition(wiredPrefs.selectedNetwork(in: [wifi, ethernet]) == ethernet)
        precondition(wiredPrefs.selectedNetwork(in: [wifi, reattached]) == nil)
        precondition(wiredPrefs.selectedNetwork(in: []) == nil)
        precondition(wiredPrefs.providesExit(sharingLAN: false))
        let pauseDate = Date(timeIntervalSince1970: 100)
        let paused = H2TVPNPreferences.WiFiGateway(["enabled": true, "exit": false, "exitPausedAt": pauseDate, "subnet": "10.0.0.0/24"])
        precondition(paused.exitPausedAt == pauseDate && !paused.providesExit(sharingLAN: true))
        precondition(H2TVPNPreferences.WiFiGateway(paused.stored) == paused)
        let independent = H2TVPNPreferences.WiFiGateway(["enabled": false, "exit": true, "independentExit": true])
        precondition(independent.providesExit(sharingLAN: false))
        precondition(independent.selectedNetwork(in: [wifi, ethernet]) == nil)
        let dormant = H2TVPNPreferences.WiFiGateway(["enabled": false, "ssid": "Home", "exit": true])
        precondition(!dormant.providesExit(sharingLAN: false))
        print("Physical network pinning, Ethernet reconnect, independent exit and LAN isolation passed")

        let hostDomain = "zheadscale-host-test-" + UUID().uuidString
        let tunnelDomain = "zheadscale-tunnel-test-" + UUID().uuidString
        let host = UserDefaults(suiteName: hostDomain)!
        let tunnel = UserDefaults(suiteName: tunnelDomain)!
        defer {
            host.removePersistentDomain(forName: hostDomain)
            tunnel.removePersistentDomain(forName: tunnelDomain)
        }

        var profiles = try H2TProfileDocument.load(from: host)
        profiles.override = H2TRouteOverride(route: H2TProfileRoute(), networkKey: "wifi:Home")
        try profiles.save(to: host)
        host.set(["enabled": true, "ssid": "Home", "subnet": "192.168.10.0/24", "exit": true],
                 forKey: "wifiGatewaySettings")
        host.set(true, forKey: "localJITEnabled")
        host.set("test-key", forKey: "headscaleAuthKey")
        let encoded = try H2TVPNPreferences(from: host).encode()
        precondition(encoded.range(of: Data("test-key".utf8)) == nil)

        let decoded = try PropertyListDecoder().decode(H2TVPNPreferences.self, from: encoded)
        precondition(decoded.wifiGateway?.selectedNetwork(in: [ethernet, wifi]) == wifi)
        precondition(decoded.wifiGateway?.selectedNetwork(in: [foreign]) == nil)
        precondition(decoded.wifiGateway?.providesExit(sharingLAN: false) == false)
        precondition(decoded.wifiGateway?.providesExit(sharingLAN: true) == true)
        try decoded.install(in: tunnel)
        let imported = try H2TProfileDocument.load(from: tunnel)
        precondition(imported == profiles)
        precondition(tunnel.dictionary(forKey: "wifiGatewaySettings")?["ssid"] as? String == "Home")
        precondition(tunnel.dictionary(forKey: "wifiGatewaySettings")?["subnet"] as? String == lan)
        precondition(tunnel.bool(forKey: "localJITEnabled"))
        precondition(tunnel.object(forKey: "headscaleAuthKey") == nil)

        tunnel.set(profiles.override!.id, forKey: H2TProfileDocument.expiredOverrideKey)
        try decoded.install(in: tunnel)
        let expired = try H2TProfileDocument.load(from: tunnel)
        precondition(expired.override == nil)

        let server = "https://headscale.example.org"
        let login = server + "/register/test-request"
        tunnel.set("awaiting-registration", forKey: "tunnelState")
        tunnel.set(H2TGatewayPhase.advertising.rawValue, forKey: "wifiGatewayPhase")
        tunnel.set(normalized, forKey: "advertisedSubnet")
        // Old releases stored periodic counters. Ignore them even on upgrade.
        tunnel.set(5000, forKey: "packetRxBytes")
        tunnel.set(6000, forKey: "packetTxBytes")
        let report = H2TVPNRuntime(from: tunnel, server: server, registrationURL: login,
                                   localWiFiSubnet: lan, localNetworks: [wifi, ethernet])
        let restored = try JSONDecoder().decode(H2TVPNRuntime.self, from: JSONEncoder().encode(report))
        precondition(restored.received == 0 && restored.sent == 0)
        let current = H2TVPNRuntime(from: tunnel, server: server, registrationURL: "",
                                    incoming: ["192.168.9.0/24", "0.0.0.0/0", "8.8.8.4/31", "1.1.1.1/32", "10.0.0.0/8"],
                                    traffic: (received: 5_000_000_000, sent: 9_000_000_000))
        let sampled = try JSONDecoder().decode(H2TVPNRuntime.self, from: JSONEncoder().encode(current))
        precondition(sampled.received == 5_000_000_000 && sampled.sent == 9_000_000_000)
        precondition(restored.installedExternal == nil)
        let active = sampled.installedExternal ?? []
        precondition(active == ["8.8.8.4/31", "1.1.1.1/32"])
        precondition(H2TWiFiRoutes.matchedExternal("8.8.8.5", in: active) == "8.8.8.4/31")
        precondition(H2TWiFiRoutes.matchedExternal("1.1.1.1", in: active) == "1.1.1.1/32")
        for address in ["8.8.8.3", "8.8.8.6", "1.1.1.1/32", "10.0.0.1", "::1", "1.1.1.999"] {
            precondition(H2TWiFiRoutes.matchedExternal(address, in: active) == nil)
        }
        precondition(restored.server == server && restored.registrationURL == login)
        precondition(restored.localWiFiSubnet == lan && restored.gatewayPhase == .advertising)
        precondition(restored.localNetworks == [wifi, ethernet] && restored.advertisedSubnet == normalized)
        precondition(restored.phase == "awaiting-registration")
        precondition(restored.expiredOverrideID == profiles.override?.id)
        precondition(tunnel.object(forKey: "registrationURL") == nil)
        host.set(["enabled": true, "ssid": "Home", "subnet": normalized, "exit": false],
                 forKey: "wifiGatewaySettings")
        let multiple = try H2TVPNPreferences(from: host).encode()
        try PropertyListDecoder().decode(H2TVPNPreferences.self, from: multiple).install(in: tunnel)
        precondition(tunnel.dictionary(forKey: "wifiGatewaySettings")?["subnet"] as? String == normalized)
        host.set(wiredPrefs.stored, forKey: "wifiGatewaySettings")
        let wiredData = try H2TVPNPreferences(from: host).encode()
        try PropertyListDecoder().decode(H2TVPNPreferences.self, from: wiredData).install(in: tunnel)
        let wiredRoundTrip = try H2TVPNPreferences(from: tunnel)
        precondition(wiredRoundTrip.wifiGateway == wiredPrefs)
        let publicPrefs = H2TVPNPreferences.WiFiGateway([
            "acceptRoutes": true, "sharePublic": true, "publicRoutes": "example.org,8.8.8.8"])
        host.set(publicPrefs.stored, forKey: "wifiGatewaySettings")
        let routed = try H2TVPNPreferences(from: host).encode()
        try PropertyListDecoder().decode(H2TVPNPreferences.self, from: routed).install(in: tunnel)
        let actual = try H2TVPNPreferences(from: tunnel).wifiGateway
        precondition(actual == publicPrefs && actual?.exit == false && actual?.enabled == false)
        precondition(H2TWiFiRoutes.incoming(["0.0.0.0/0","100.64.1.0/24","127.0.0.1/32","10.7.0.0/16","192.168.9.4/32","8.8.8.8/32","8.8.8.8/32","10.50.0.0/24"],
            excluding: ["192.168.9.0/24"], jit: true) == ["10.50.0.0/24","8.8.8.8/32"])
        precondition(H2TWiFiRoutes.incoming([], excluding: [], jit: false).isEmpty)
        let existingShare = H2TVPNPreferences.WiFiGateway(["enabled": true, "ssid": "WiFi",
            "subnet": "192.168.8.0/24", "exit": true, "independentExit": true])
        var nextShare = existingShare.stored
        nextShare["acceptRoutes"] = true
        nextShare["sharePublic"] = true
        nextShare["publicRoutes"] = "example.org"
        precondition(existingShare.sameLocalAndExit(as: H2TVPNPreferences.WiFiGateway(nextShare)))
        nextShare["exit"] = false
        precondition(!existingShare.sameLocalAndExit(as: H2TVPNPreferences.WiFiGateway(nextShare)))
        let saved = ["8.8.8.8/32", "192.168.9.4/32"]
        precondition(H2TWiFiRoutes.reconcile(enabled: true, confirmed: nil, installed: saved,
                                            excluding: ["192.168.9.0/24"], jit: false) == ["8.8.8.8/32"])
        precondition(H2TWiFiRoutes.reconcile(enabled: true, confirmed: [], installed: saved,
                                            excluding: [], jit: false).isEmpty)
        precondition(H2TWiFiRoutes.reconcile(enabled: false, confirmed: saved, installed: saved,
                                            excluding: [], jit: false).isEmpty)
        precondition(publicPrefs.receivePolicy(scope: nil).legacyAll)
        var profilesForSites = H2TProfileDocument(profiles: [
            H2TNetworkProfile(id: "main", name: "Equal", match: .fallback),
            H2TNetworkProfile(id: "cell", name: "Equal", match: .cellular)
        ])
        let key = profilesForSites.routeSourceKey(server: server, network: .wifi("Home"))!
        let otherServer = profilesForSites.routeSourceKey(server: "https://two.example.org", network: .wifi("Home"))
        let otherProfile = profilesForSites.routeSourceKey(server: server, network: .cellular)
        precondition(key != otherServer && key != otherProfile)
        profilesForSites.profiles[0].name = "Updated"
        precondition(profilesForSites.routeSourceKey(server: server, network: .wifi("Home")) == key)
        profilesForSites.override = H2TRouteOverride(route: .init(), networkKey: nil, profileID: "main")
        precondition(profilesForSites.routeSourceKey(server: server, network: .cellular) == key)
        profilesForSites.override = H2TRouteOverride(route: .init(), networkKey: nil)
        precondition(profilesForSites.routeSourceKey(server: server, network: .cellular) != key)
        var sites = wiredPrefs.stored
        sites["acceptRoutes"] = false
        sites["acceptLAN"] = false
        sites["routeSources"] = [key: ["peers": ["router", "office"], "owner": ["phone"]]]
        host.set(sites, forKey: "wifiGatewaySettings")
        let scopedData = try H2TVPNPreferences(from: host).encode()
        try PropertyListDecoder().decode(H2TVPNPreferences.self, from: scopedData).install(in: tunnel)
        let scopedGateway = try H2TVPNPreferences(from: tunnel).wifiGateway!
        precondition(scopedGateway.sameLocalAndExit(as: wiredPrefs))
        precondition(!scopedGateway.receivePolicy(scope: otherServer).enabled)
        precondition(!scopedGateway.receivePolicy(scope: otherProfile).enabled)
        precondition(!scopedGateway.receivePolicy(scope: nil).enabled)
        let scoped = scopedGateway.receivePolicy(scope: key)
        precondition(scoped.usesExternal && scoped.sourceIDs == ["router", "office"] && !scoped.lan && !scoped.legacyAll)
        var withoutExternal = sites
        withoutExternal["acceptLAN"] = true
        withoutExternal["sharePublic"] = true
        withoutExternal["publicRoutes"] = "example.org"
        withoutExternal.removeValue(forKey: "routeSources")
        let manualOnly = H2TVPNPreferences.WiFiGateway(withoutExternal)
        precondition(manualOnly.receivePolicy(scope: key).lan && !manualOnly.receivePolicy(scope: key).usesExternal)
        precondition(manualOnly.sharePublic == true && manualOnly.publicRoutes == "example.org")
        let mixed = ["192.168.1.0/24", "8.8.8.8/32", "10.7.0.1/32", "100.64.0.3/32", "1.1.1.0/24",
                     "0.0.0.0/0", "224.1.1.1/32", "192.0.2.1/32", "198.18.0.1/32", "9.0.0.0/8"]
        precondition(scoped.routes(confirmed: mixed, installed: [], local: ["1.1.1.0/24"], jit: true) == ["8.8.8.8/32"])
        precondition(scoped.routes(confirmed: nil, installed: mixed, local: [], jit: false).isEmpty)
        let localOnly = H2TReceivePolicy(lan: true)
        precondition(localOnly.routes(confirmed: mixed, installed: [], local: [], jit: true) == ["192.168.1.0/24"])
        var combined = scoped
        combined.lan = true
        precondition(combined.routes(confirmed: mixed, installed: [], local: [], jit: true) ==
                     ["1.1.1.0/24", "192.168.1.0/24", "8.8.8.8/32"])
        precondition(combined.routes(confirmed: nil, installed: mixed, local: [], jit: true) == ["192.168.1.0/24"])
        precondition(combined.routes(confirmed: [], installed: mixed, local: [], jit: true).isEmpty)
        print("Independent publication, scoped public sources, LAN reception, legacy and JIT exclusions passed")
        print("Headscale standalone preferences, override expiration and registration messaging passed")
    }
}
