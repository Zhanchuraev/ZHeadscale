import Foundation

enum H2TServerAddress {
    static let personal = (Bundle.main.object(forInfoDictionaryKey: "ZHeadscalePersonalServer") as? String)
        .flatMap(normalize)

    static func normalize(_ input: String) -> String? {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              var parts = URLComponents(string: address.contains("://") ? address : "https://" + address),
              parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        parts.scheme = "https"
        parts.host = host.lowercased()
        parts.path = ""
        if parts.port == 443 { parts.port = nil }
        return parts.url?.absoluteString
    }

    static func displayName(_ address: String) -> String {
        guard let value = normalize(address) else { return "Сервер не выбран" }
        return String(value.dropFirst("https://".count))
    }

    private static let preferenceKeys = [
        "networkProfiles.v1", "expiredProfileOverrideID", "wifiGatewaySettings", "publicRouteCatalog.v1",
        "exitPolicyMode", "exitPolicySSIDs", "preferredExitNodeID",
        "allowLocalNetwork", "useNetworkDNSInSplitTunnel"
    ]

    static func activatePreferences(for address: String, previous: String?, defaults: UserDefaults) {
        let activeKey = "activeHeadscaleSettingsAddress"
        let current = defaults.string(forKey: activeKey) ?? previous.flatMap(normalize) ?? address
        if current != address {
            var backup = [String: Any]()
            for key in preferenceKeys { backup[key] = defaults.object(forKey: key) }
            defaults.set(backup, forKey: "headscaleSettings." + current)
            let restored = defaults.dictionary(forKey: "headscaleSettings." + address) ?? [:]
            for key in preferenceKeys {
                if let value = restored[key] { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.set(address, forKey: activeKey)
    }
}
