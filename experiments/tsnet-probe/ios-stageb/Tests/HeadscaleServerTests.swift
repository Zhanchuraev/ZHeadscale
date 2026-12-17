import Foundation

@main
struct HeadscaleServerTests {
    static func main() {
        let home = "https://headscale.example.org"
        let other = "https://vpn.example.org:8443"
        precondition(H2TServerAddress.normalize(" Headscale.EXAMPLE.org/ ") == home)
        precondition(H2TServerAddress.normalize("https://headscale.example.org:443") == home)
        precondition(H2TServerAddress.normalize("vpn.example.org:8443") == other)
        precondition(H2TServerAddress.normalize("http://vpn.example.org") == nil)
        precondition(H2TServerAddress.normalize("https://user:pass@vpn.example.org") == nil)
        precondition(H2TServerAddress.normalize("https://vpn.example.org/register/device") == nil)
        precondition(H2TServerAddress.normalize("https://vpn.example.org?key=test") == nil)
        precondition(H2TServerAddress.normalize("https://vpn.example.org:65536") == nil)

        let domain = "zheadscale-server-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let homeProfile = Data([1, 2, 3])
        let otherProfile = Data([9, 8, 7])
        defaults.set(homeProfile, forKey: "networkProfiles.v1")
        defaults.set(homeProfile, forKey: "publicRouteCatalog.v1")
        defaults.set(["enabled": true, "ssid": "Home"], forKey: "wifiGatewaySettings")
        H2TServerAddress.activatePreferences(for: other, previous: home, defaults: defaults)
        precondition(defaults.data(forKey: "networkProfiles.v1") == nil)
        precondition(defaults.dictionary(forKey: "wifiGatewaySettings") == nil)
        precondition(defaults.data(forKey: "publicRouteCatalog.v1") == nil)
        defaults.set(otherProfile, forKey: "networkProfiles.v1")
        H2TServerAddress.activatePreferences(for: home, previous: other, defaults: defaults)
        precondition(defaults.data(forKey: "networkProfiles.v1") == homeProfile)
        precondition(defaults.data(forKey: "publicRouteCatalog.v1") == homeProfile)
        precondition(defaults.dictionary(forKey: "wifiGatewaySettings")?["ssid"] as? String == "Home")
        H2TServerAddress.activatePreferences(for: other, previous: home, defaults: defaults)
        precondition(defaults.data(forKey: "networkProfiles.v1") == otherProfile)
        precondition(defaults.dictionary(forKey: "wifiGatewaySettings") == nil)
        print("Headscale URL validation and server settings isolation passed")
    }
}
