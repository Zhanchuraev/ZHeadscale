import Foundation
import NetworkExtension
@main
struct TunnelNetworkSettingsTests {
    static func main() {
        func settings(_ full: Bool, _ magic: Bool, _ servers: [String] = [], _ domains: [String] = ["mesh.example"]) -> NEPacketTunnelNetworkSettings {
            h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: full,
                dnsServers: servers, dnsDomains: domains, magicDNS: magic)
        }
        let split = settings(false, true)
        precondition(split.dnsSettings?.servers == ["100.100.100.100"])
        precondition(split.dnsSettings?.matchDomains == ["mesh.example"])
        precondition(split.ipv4Settings?.includedRoutes?.first?.destinationAddress == "100.64.0.0")
        let received = ["192.168.10.0/24", "10.12.0.0/16", "8.8.8.8/32", "8.8.8.8/32",
                        "0.0.0.0/0", "100.65.1.2/32", "127.0.0.1/32", "10.7.0.0/16", "8.8.8.1/24"]
        let splitSites = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: false,
            dnsServers: [], dnsDomains: ["mesh.example"], magicDNS: true,
            siteDomains: ["video.example", "video.example", "."])
        precondition(splitSites.dnsSettings?.matchDomains == ["mesh.example", "video.example"])
        precondition(splitSites.dnsSettings?.searchDomains == ["mesh.example"])
        precondition(splitSites.dnsSettings?.matchDomainsNoSearch == true)
        let contiguous = (0..<256).map { "9.9.9.\($0)/32" }
        let dense = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: false,
            dnsServers: [], dnsDomains: [], magicDNS: false, incomingRoutes: contiguous)
        precondition(dense.ipv4Settings?.includedRoutes?.map(\.destinationAddress) == ["100.64.0.0", "9.9.9.0"])
        precondition(dense.ipv4Settings?.includedRoutes?.last?.destinationSubnetMask == "255.255.255.0")
        let withGap = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: false,
            dnsServers: [], dnsDomains: [], magicDNS: false, localWiFiPrefix: "9.9.9.0/25", incomingRoutes: contiguous)
        precondition(withGap.ipv4Settings?.includedRoutes?.map(\.destinationAddress) == ["100.64.0.0", "9.9.9.128"])
        precondition(withGap.ipv4Settings?.includedRoutes?.last?.destinationSubnetMask == "255.255.255.128")
        let selected = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: false,
            dnsServers: [], dnsDomains: [], magicDNS: false, localJIT: true,
            localWiFiPrefix: "192.168.10.0/24", incomingRoutes: received)
        let installed = selected.ipv4Settings?.includedRoutes ?? []
        precondition(installed.map(\.destinationAddress) == ["100.64.0.0", "10.7.0.1", "10.12.0.0", "8.8.8.8"])
        precondition(installed.map(\.destinationSubnetMask) == ["255.192.0.0", "255.255.255.255", "255.255.0.0", "255.255.255.255"])
        precondition(selected.dnsSettings == nil)
        let originalExit = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: true,
            dnsServers: [], dnsDomains: [], magicDNS: false, incomingRoutes: received)
        precondition(originalExit.ipv4Settings?.includedRoutes?.map(\.destinationAddress) == ["0.0.0.0"])
        let full = settings(true, true)
        precondition(full.dnsSettings?.servers == ["100.100.100.100"])
        precondition(full.dnsSettings?.matchDomains == [""])
        precondition(full.dnsSettings?.searchDomains == ["mesh.example"])
        precondition(full.ipv4Settings?.includedRoutes?.first?.destinationAddress == "0.0.0.0")
        precondition(settings(true, false).dnsSettings?.servers == ["1.1.1.1", "1.0.0.1"])
        precondition(settings(true, false, ["9.9.9.9"]).dnsSettings?.servers == ["9.9.9.9"])
        precondition(settings(false, false, [], []).dnsSettings == nil)
        precondition(settings(false, false, ["9.9.9.9"]).dnsSettings?.servers == ["9.9.9.9"])
        precondition(full.mtu == 1280)
        precondition(split.ipv4Settings?.addresses == ["100.101.102.10"])
        precondition(split.ipv4Settings?.includedRoutes?.count == 1)
        for fullTunnel in [false, true] {
            let combined = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: fullTunnel,
                dnsServers: [], dnsDomains: ["mesh.example"], magicDNS: true, localJIT: true)
            precondition(combined.ipv4Settings?.addresses == ["100.101.102.10", "10.7.1.1"])
            precondition(combined.ipv4Settings?.includedRoutes?.map(\.destinationAddress)
                         == [fullTunnel ? "0.0.0.0" : "100.64.0.0", "10.7.0.1"])
            precondition(combined.ipv4Settings?.includedRoutes?.last?.destinationSubnetMask == "255.255.255.255")
            precondition(combined.ipv4Settings?.excludedRoutes?.isEmpty != false)
            precondition(combined.dnsSettings?.matchDomains == (fullTunnel ? [""] : ["mesh.example"]))
        }

        // A LAN exception is an exact excluded route, not a system-wide
        // excludeLocalNetworks flag. Check the same settings on both SDKs.
        for fullTunnel in [false, true] {
            for allowLAN in [false, true] {
                let combined = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: fullTunnel,
                    dnsServers: [], dnsDomains: ["mesh.example"], magicDNS: true,
                    localJIT: true, allowLocalNetwork: allowLAN, localWiFiPrefix: "192.168.10.0/24")
                let excluded = combined.ipv4Settings?.excludedRoutes ?? []
                let shouldExclude = fullTunnel && allowLAN
                precondition(excluded.map(\.destinationAddress) == (shouldExclude ? ["192.168.10.0"] : []))
                precondition(excluded.map(\.destinationSubnetMask) == (shouldExclude ? ["255.255.255.0"] : []))
                precondition(combined.ipv4Settings?.includedRoutes?.map(\.destinationAddress)
                             == [fullTunnel ? "0.0.0.0" : "100.64.0.0", "10.7.0.1"])
                precondition(combined.dnsSettings?.matchDomains == (fullTunnel ? [""] : ["mesh.example"]))
            }
        }
        let noPrefix = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: true,
            dnsServers: [], dnsDomains: [], magicDNS: false, allowLocalNetwork: true)
        precondition(noPrefix.ipv4Settings?.excludedRoutes?.isEmpty != false)
        precondition(full.ipv4Settings?.excludedRoutes?.isEmpty != false)

        let networkDNS = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: false,
            dnsServers: [], dnsDomains: ["mesh.example"], magicDNS: true,
            localJIT: true, useNetworkDNSInSplitTunnel: true)
        precondition(networkDNS.dnsSettings == nil)
        precondition(networkDNS.ipv4Settings?.includedRoutes?.map(\.destinationAddress)
                     == ["100.64.0.0", "10.7.0.1"])
        let exitDNS = h2tTunnelSettings(ipv4: "100.101.102.10", fullTunnel: true,
            dnsServers: [], dnsDomains: ["mesh.example"], magicDNS: true,
            useNetworkDNSInSplitTunnel: true)
        precondition(exitDNS.dnsSettings?.servers == ["100.100.100.100"])
        precondition(exitDNS.dnsSettings?.matchDomains == [""])

        let jit = H2TLocalJIT(tailnetIPv4: "100.101.102.10")
        let tcpHeader: [UInt8] = [0x12, 0x34, 0xc0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 2, 0xff, 0xff, 0xab, 0xcd, 0, 0]
        let ipv4Header: [UInt8] = [0x45, 0, 0, 40, 0, 0, 0, 0, 64, 6, 0x12, 0x34]
        for src: [UInt8] in [[10,7,1,1], [100,101,102,10]] {
            let packet = Data(ipv4Header + src + [10,7,0,1] + tcpHeader)
            let reply = jit.reflectedPacket(packet)!
            precondition(Array(reply.prefix(12)) == ipv4Header)
            precondition(Array(reply[12..<20]) == [10,7,0,1] + src)
            precondition(Array(reply.suffix(20)) == tcpHeader)
            precondition(H2TLocalJIT.isLocalPeer(reply, at: 12))
            precondition(jit.reflectedPacket(Data(packet.dropLast())) == nil)
        }
        let unrelated = Data(ipv4Header + [100,101,102,10,100,101,102,2] + tcpHeader)
        precondition(!H2TLocalJIT.isLocalPeer(unrelated, at: 16))
        precondition(jit.reflectedPacket(unrelated) == nil)
        let unexpectedSource = Data(ipv4Header + [192,168,1,8,10,7,0,1] + tcpHeader)
        precondition(jit.reflectedPacket(unexpectedSource) == nil)
        print("PASS: route, DNS and local JIT packet assertions")
    }
}
