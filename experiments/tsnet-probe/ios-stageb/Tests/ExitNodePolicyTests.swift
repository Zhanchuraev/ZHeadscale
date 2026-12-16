import Foundation
@main
struct ExitNodePolicyTests {
    static func main() {
        var dnsDoc = H2TProfileDocument(profiles: [
            .init(name: "Wi-Fi", match: .wifi, ssids: ["Room"]),
            .init(name: "Other", match: .otherWiFi),
            .init(name: "Fallback", match: .fallback)
        ])
        try! dnsDoc.setNetworkDNS(true, for: .wifi("Room"))
        precondition(dnsDoc.profiles[0].route.networkDNS && !dnsDoc.profiles[1].route.networkDNS)
        precondition(!dnsDoc.profiles[2].route.networkDNS && dnsDoc.override == nil)
        dnsDoc.override = .init(route: .init(), networkKey: "wifi:Room")
        try! dnsDoc.setNetworkDNS(true, for: .wifi("Room"))
        precondition(dnsDoc.override?.route.networkDNS == true && dnsDoc.override?.networkKey == "wifi:Room")
        print("DNS routing and temporary selection checks passed")
        var checks = 0
        func check(_ mode: String, _ ssid: String?, _ preferred: String = "cloud",
                   _ current: String = "", _ available: [String] = ["cloud", "alternate-exit"], _ expected: String?) {
            let actual = H2TExitNodePolicy.selectedID(mode: mode, ssid: ssid, allowedSSIDs: ["ExampleWiFi"],
                preferredID: preferred, currentID: current, availableIDs: available)
            precondition(actual == expected, "mode=\(mode), ssid=\(ssid ?? "nil"): \(String(describing: actual)) != \(String(describing: expected))")
            checks += 1
        }
        check("automatic", "ExampleWiFi", "cloud", "", ["cloud", "alternate-exit"], "cloud")
        check("automatic", "Other WiFi", "cloud", "cloud", ["cloud"], "")
        check("automatic", nil, "cloud", "cloud", ["cloud"], "") // cellular / unknown SSID
        check("automatic", "examplewifi", "cloud", "", ["cloud"], "") // exact SSID
        check("on", nil, "cloud", "", ["cloud"], "cloud")
        check("off", "ExampleWiFi", "cloud", "cloud", ["cloud"], "")
        check("on", nil, "alternate-exit", "cloud", ["cloud", "alternate-exit"], "alternate-exit") // switch while on
        check("on", nil, "missing", "alternate-exit", ["cloud", "alternate-exit"], "alternate-exit") // stable fallback
        check("on", nil, "missing", "", ["cloud", "alternate-exit"], "cloud")
        check("on", nil, "cloud", "", [], nil)
        check("invalid", "ExampleWiFi", "cloud", "cloud", ["cloud"], "")
        try! testProfiles()
        print("PASS: \(checks) legacy exit-node policy cases and profile migration, precedence, conflicts and persistence")
    }

    static func testProfiles() throws {
        for mode in ["automatic", "on", "off"] {
            let suite = "h2t-profile-test-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(mode, forKey: "exitPolicyMode")
            defaults.set(["ExampleWiFi", "Lab WiFi"], forKey: "exitPolicySSIDs")
            defaults.set("cloud", forKey: "preferredExitNodeID")
            defaults.set(true, forKey: "allowLocalNetwork")
            defaults.set(true, forKey: "useNetworkDNSInSplitTunnel")
            defaults.set(true, forKey: "connectionPaused")
            defaults.set(true, forKey: "localJITEnabled")
            var doc = try H2TProfileDocument.load(from: defaults)
            let revision = doc.revision
            let reread = try H2TProfileDocument.load(from: defaults)
            precondition(revision == reread.revision)
            for (network, exit) in [(H2TProfileNetwork.wifi("ExampleWiFi"), true),
                                    (.wifi("Lab WiFi"), true), (.wifi("LAB WIFI"), false),
                                    (.wifi(nil), false), (.cellular, false), (.other, false)] {
                let route = doc.selection(for: network).route
                let wanted = mode == "automatic" ? exit : mode == "on"
                precondition((route.exitID != nil) == wanted)
                precondition(route.allowLAN && route.networkDNS)
                if wanted { precondition(route.selectedExit(current: "alternate-exit", available: ["alternate-exit"], online: []) == "alternate-exit") }
            }
            precondition(defaults.bool(forKey: "connectionPaused") && defaults.bool(forKey: "localJITEnabled"))
            var stale = doc
            let exampleNetwork = H2TProfileNetwork.wifi("ExampleWiFi")
            let item = H2TRouteOverride(route: .init(), networkKey: exampleNetwork.key)
            doc.override = item
            try doc.save(to: defaults)
            precondition(doc.selection(for: exampleNetwork).name == "Временный маршрут")
            precondition(doc.selection(for: .cellular).name == "Мобильная сеть")
            defaults.set(item.id, forKey: H2TProfileDocument.expiredOverrideKey)
            let expired = try H2TProfileDocument.load(from: defaults)
            precondition(expired.override == nil)
            precondition((try? stale.save(to: defaults)) == nil)
            doc.profiles.append(.init(name: "Duplicate", match: .wifi, ssids: ["ExampleWiFi"]))
            precondition((try? doc.save(to: defaults)) == nil)
            let pinned = H2TProfileRoute(exitID: "cloud")
            precondition(pinned.selectedExit(current: "other", available: ["cloud", "other"], online: ["other"]) == nil)
            precondition(pinned.selectedExit(current: "", available: ["cloud"], online: ["cloud"]) == "cloud")
            var invalid = expired
            invalid.profiles.removeAll { $0.match == .fallback }
            precondition((try? invalid.validate()) == nil)
        }
    }
}
