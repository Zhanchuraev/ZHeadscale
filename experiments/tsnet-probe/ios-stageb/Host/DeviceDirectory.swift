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

// A panel is always selected from an authenticated network map, never from
// a URL in a bookmark, a node name, a QR code or an external deep link.
struct ZRouterEndpoint: Equatable, Identifiable {
    enum Page: String, CaseIterable {
        case monitor = "#overview", files = "?tab=usb#files", lists = "#publish"
        case health = "#diagnostics", routers = "#fleet"
        case topology = "#topology", priorities = "#path-choice", paths = "#routing"
        case monitoring = "#monitor", automation = "#automation"

        var detail: String {
            switch self {
            case .monitor: return "Состояние и нагрузка роутера"
            case .files: return "USB, очередь передачи и общий доступ"
            case .lists: return "Трафик списков, резервные источники по приоритету и фактические пути"
            case .health: return "Сопоставление задержек и нагрузки"
            case .routers: return "Карта роутеров и групповые политики"
            case .topology: return "Связи устройств в сети"
            case .priorities: return "Выбор приоритетной сети"
            case .paths: return "Проверка правил и путей трафика"
            case .monitoring: return "История состояния и устройства"
            case .automation: return "Проверки и задания панели"
            }
        }
        var title: String {
            switch self {
            case .monitor: return "Системный монитор"
            case .files: return "Файлы USB"
            case .lists: return "Публикация маршрутов"
            case .health: return "Диагностика роутера"
            case .routers: return "Мои роутеры"
            case .topology: return "Карта сети"
            case .priorities: return "Приоритет сетей"
            case .paths: return "Карта маршрутов"
            case .monitoring: return "Состояние сети"
            case .automation: return "Автоматизация"
            }
        }
        var icon: String {
            switch self {
            case .monitor: return "gauge.with.dots.needle.67percent"
            case .files: return "externaldrive"
            case .lists: return "arrow.up.arrow.down"
            case .health: return "waveform.path.ecg"
            case .routers: return "wifi.router"
            case .topology: return "network"
            case .priorities: return "list.number"
            case .paths: return "arrow.triangle.branch"
            case .monitoring: return "chart.xyaxis.line"
            case .automation: return "clock.arrow.circlepath"
            }
        }
    }

    let id: String
    let ip: String
    let port: Int
    let server: String
    let owner: String
    let page: Page
    let url: URL

    static func address(_ raw: String) -> Bool {
        let numbers = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard raw != "100.100.100.100", numbers.count == 4, numbers.first == "100",
              let second = UInt8(numbers[1]), (64...127).contains(second) else { return false }
        return numbers.allSatisfy { octet in UInt8(octet).map { String($0) == String(octet) } ?? false }
    }

    init?(device: H2TDevice, port: String, server: String, owner: String, page: Page) {
        guard !server.isEmpty, Self.address(owner), !device.id.isEmpty,
              !device.selfDevice, device.online, let ip = device.ips.first(where: Self.address),
              ip != owner, let number = Int(port), String(number) == port,
              (1...65535).contains(number),
              let url = URL(string: "http://\(ip):\(number)/\(page.rawValue)") else { return nil }
        self.id = device.id
        self.ip = ip
        self.port = number
        self.server = server
        self.owner = owner
        self.page = page
        self.url = url
    }

    func matches(_ devices: [H2TDevice], server: String?, owner: String) -> Bool {
        let peers = devices.filter { $0.id == id || $0.ips.contains(ip) }
        return server == self.server && owner == self.owner && peers.count == 1 &&
            peers[0].id == id && peers[0].online && !peers[0].selfDevice && peers[0].ips.contains(ip)
    }

    func permits(_ target: URL?) -> Bool {
        guard let target, target.scheme == url.scheme, target.user == nil, target.password == nil,
              target.host == ip, target.port == port else { return false }
        return true
    }
}
