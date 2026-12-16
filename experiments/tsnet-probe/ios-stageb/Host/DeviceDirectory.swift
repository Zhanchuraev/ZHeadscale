import Foundation

struct H2TDevice: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let dnsName: String
    let ips: [String]
    let os: String
    let online: Bool
    let exitNodeOption: Bool
    let exitNode: Bool
    let selfDevice: Bool
    let rxBytes: Int64
    let txBytes: Int64
    let relay: String
    let directAddress: String

    enum CodingKeys: String, CodingKey {
        case id, name, dnsName, ips, os, online, exitNodeOption, exitNode, rxBytes, txBytes, relay, directAddress
        case selfDevice = "self"
    }

    var title: String { name.isEmpty ? (dnsName.isEmpty ? id : dnsName) : name }
    var address: String { ips.first ?? "Нет адреса" }
    var pingAddress: String? { ips.first { $0.contains(".") } }

    var symbol: String {
        let platform = os.lowercased()
        if platform.contains("ipad") { return "ipad" }
        if platform.contains("tvos") || platform.contains("appletv") { return "appletv" }
        if platform.contains("ios") || platform.contains("android") { return "iphone" }
        if platform.contains("router") || platform.contains("openwrt") { return "wifi.router" }
        if platform.contains("mac") { return "laptopcomputer" }
        if platform.contains("windows") { return "desktopcomputer" }
        if platform.contains("linux") { return "server.rack" }
        return "network"
    }
}

enum ZDeviceFilter: String, CaseIterable {
    case all = "Все устройства"
    case online = "В сети"
    case offline = "Не в сети"
    case exits = "Exit Node"
    case favorites = "Закреплённые"
}

/// A probe result only belongs to the same live peer and the same IPv4 address.
enum ZPeerProbe {
    static func retainedIDs(from old: [H2TDevice], to next: [H2TDevice]) -> Set<String> {
        var addresses = [String: String]()
        for device in old where device.online && !device.selfDevice && !device.id.isEmpty {
            addresses[device.id] = device.pingAddress
        }
        return Set(next.compactMap { device -> String? in
            guard device.online, !device.selfDevice, let address = device.pingAddress,
                  addresses[device.id] == address else { return nil }
            return device.id
        })
    }
}

/// Refresh the list only when a source changes. Tunnel statistics are independent.
struct ZDeviceQuery: Equatable {
    let devices: [H2TDevice]
    let aliases: [String: String]
    let server: String
    let bookmarks: Data
    let text: String
    let filter: ZDeviceFilter
}

struct ZDeviceDirectory {
    struct Row: Identifiable {
        let peer: H2TDevice
        let name: String
        var id: String { peer.id }
    }

    private(set) var favorites: [Row] = []
    private(set) var others: [Row] = []
    private(set) var online = 0
    private(set) var total = 0
    var count: Int { favorites.count + others.count }

    init() {}

    init(_ input: ZDeviceQuery, pinned: Set<String>) {
        let words = input.text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var seen = Set<String>()
        for peer in input.devices where !peer.selfDevice && !peer.id.isEmpty {
            guard seen.insert(peer.id).inserted else { continue }
            total += 1
            if peer.online { online += 1 }
            let favorite = pinned.contains(peer.id)
            switch input.filter {
            case .online: guard peer.online else { continue }
            case .offline: guard !peer.online else { continue }
            case .exits: guard peer.exitNode || peer.exitNodeOption else { continue }
            case .favorites: guard favorite else { continue }
            case .all: break
            }
            let name = peer.ips.lazy.compactMap { input.aliases[$0] }.first ?? peer.title
            if !words.isEmpty {
                let fields = [name, peer.title, peer.dnsName, peer.os] + peer.ips
                guard words.allSatisfy({ word in
                    fields.contains { $0.localizedCaseInsensitiveContains(word) }
                }) else { continue }
            }
            let row = Row(peer: peer, name: name)
            if favorite { favorites.append(row) } else { others.append(row) }
        }
        func before(_ lhs: Row, _ rhs: Row) -> Bool {
            if lhs.peer.online != rhs.peer.online { return lhs.peer.online }
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
        favorites.sort(by: before)
        others.sort(by: before)
    }
}

/// Seconds elapsed in the foreground, measured independently of the wall clock.
struct ZTrafficSample {
    let uptime: TimeInterval
    let rx, tx: Int64

    func rate(since previous: Self) -> (download: Int64, upload: Int64)? {
        let elapsed = uptime - previous.uptime
        guard elapsed >= 1, elapsed <= 6, previous.rx >= 0, previous.tx >= 0,
              rx >= previous.rx, tx >= previous.tx else { return nil }
        func perSecond(_ delta: Int64) -> Int64 {
            let value = Double(delta) / elapsed
            return value >= Double(Int64.max) ? Int64.max : Int64(value)
        }
        return (perSecond(rx - previous.rx), perSecond(tx - previous.tx))
    }
}
