import Foundation

// Same fixed-point values and missing-data markers as monitor_performance.go.
extension ZKeen {
    struct History: Decodable {
        let period: String
        let server_time, step: Int
        let points: [Point]
        struct Resources: Decodable { let CPU, Temp, RAM: Int? }
        struct Point: Decodable {
            let at: Int
            let resources: Resources?
            let rx, tx: Double?
        }
        struct Sample: Identifiable {
            let id, segment: Int
            let value: Double
        }
        enum Metric: String, CaseIterable {
            case temp = "Температура", cpu = "Процессор", ram = "Память", rx = "Приём", tx = "Передача"
            var unit: String {
                switch self {
                case .temp: return "°C"
                case .cpu, .ram: return "%"
                case .rx, .tx: return "КиБ/с"
                }
            }
            func value(_ p: Point) -> Double? {
                switch self {
                case .temp:
                    guard let n = p.resources?.Temp, (-400...1600).contains(n) else { return nil }
                    return Double(n) / 10
                case .cpu, .ram:
                    guard let n = self == .cpu ? p.resources?.CPU : p.resources?.RAM, (0...10000).contains(n) else { return nil }
                    return Double(n) / 100
                case .rx, .tx:
                    guard let n = self == .rx ? p.rx : p.tx, n.isFinite, n >= 0 else { return nil }
                    return n / 1024
                }
            }
        }
        func checked(_ selected: String) throws -> Self {
            guard period == selected, ["hour": 60, "day": 300, "week": 1800][period] == step,
                  (1...253402300799).contains(server_time), points.count <= 337 else { throw ZKeenError.invalid }
            var last = 0
            for point in points {
                guard point.at > last, point.at <= server_time, point.at % step == 0 else { throw ZKeenError.invalid }
                last = point.at
            }
            return self
        }
        func samples(_ metric: Metric) -> [Sample] {
            var previous: Int?
            var segment = 0
            var result: [Sample] = []
            for point in points {
                guard let value = metric.value(point) else { continue }
                if let previous, point.at - previous > step { segment += 1 }
                result.append(Sample(id: point.at, segment: segment, value: value))
                previous = point.at
            }
            return result
        }
    }

    struct LANDevice: Decodable, Identifiable {
        let id, mode: String
        let grouped: Bool
    }
    struct GroupAccess: Decodable {
        let policies: [Group]
        let members: [String: [String]]
        func editable(_ group: Group, devices: [LANDevice]) -> [String]? {
            guard let ids = members[group.name], (1...16).contains(ids.count), Set(ids).count == ids.count,
                  ids.allSatisfy({ id in devices.contains { $0.id == id && $0.grouped && $0.mode != "deny" } })
            else { return nil }
            return ids
        }
    }
    struct Group: Decodable, Identifiable {
        let name: String
        let sources: [String]
        let lists: [String: [String]]
        let dns: Bool
        var id: String { name }
        func narrowed(_ selected: Set<String>, dns: Bool) -> [String: Any]? {
            guard selected.isSubset(of: Set(sources)), selected.count != sources.count || self.dns != dns,
                  !dns || selected.contains(where: { lists[$0]?.isEmpty == false }) else { return nil }
            return ["name": name, "sources": selected.sorted(), "dns": dns]
        }
        func copy(from origin: Control, to target: String, chosen: Set<String>, devices: [LANDevice],
                  access: GroupAccess) -> [String: Any]? {
            guard origin.source != target, !origin.source.isEmpty, origin.pending == nil,
                  ZKeen.hex(origin.revision,64), origin.network.access?.policies.contains(where: { $0.name == name }) == true,
                  (1...16).contains(chosen.count) else { return nil }
            if let existing = access.policies.first(where: { $0.name.lowercased() == name.lowercased() }) {
                guard existing.name == name, let ids = access.editable(existing, devices: devices),
                      Set(ids) == chosen else { return nil }
            } else {
                guard chosen.allSatisfy({ id in devices.contains { $0.id == id && !$0.grouped && $0.mode != "deny" } })
                else { return nil }
            }
            return ["from": origin.source, "revision": origin.revision, "name": name, "ids": chosen.sorted()]
        }
    }

    struct CatalogRow: Codable, Equatable {
        var kind, name: String
        var enabled: Bool
        var entries: [String]
        var policy: String?
        var compact: Bool?
        var title: String { name.isEmpty ? (entries.first ?? "IPv4") : name }
    }
    struct Catalog: Decodable {
        let revision: String
        let enabled, pending, drift: Bool
        let entries: [String]
        let catalog: [CatalogRow]?
        static func validateFields(_ bytes: Data) throws {
            guard let body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  let raw = body["catalog"] else { throw ZKeenError.invalid }
            if raw is NSNull { return }
            guard let rows = raw as? [[String: Any]] else { throw ZKeenError.invalid }
            for item in rows {
                var fields: Set<String> = ["name", "kind", "enabled", "entries"]
                if item["kind"] as? String == "list" {
                    fields.insert("policy")
                    if item["compact"] as? Bool == true { fields.insert("compact") }
                }
                guard Set(item.keys) == fields else { throw ZKeenError.invalid }
            }
        }
        func editable() throws -> [CatalogRow] {
            guard ZKeen.hex(revision, 64), !pending, !drift else { throw ZKeenError.changed }
            if let catalog {
                let active = try Self.projection(catalog)
                guard active == entries, enabled == !active.isEmpty else { throw ZKeenError.changed }
                return catalog
            }
            // The legacy model does not have individual flags. Migrate just as the web panel does.
            var result = entries.filter { $0.contains("/") }.map {
                CatalogRow(kind: "ipv4", name: "", enabled: enabled, entries: [$0])
            }
            let names = entries.filter { !$0.contains("/") }
            if !names.isEmpty { result.append(CatalogRow(kind: "dns", name: "Сохранённые домены", enabled: enabled, entries: names)) }
            return result
        }
        static func projection(_ rows: [CatalogRow]) throws -> [String] {
            var names = Set<String>(), seen = Set<String>(), active = [String]()
            guard try JSONEncoder().encode(rows).count <= 512 * 1024 else { throw ZKeenError.oversized }
            for row in rows {
                guard row.name.unicodeScalars.count <= 64, !row.entries.isEmpty,
                      Set(row.entries).count == row.entries.count, !row.entries.contains("") else { throw ZKeenError.invalid }
                if row.kind == "ipv4" {
                    guard row.entries.count == 1, row.policy == nil, row.compact == nil else { throw ZKeenError.invalid }
                } else {
                    guard ["dns", "list"].contains(row.kind), !row.name.isEmpty, names.insert(row.name.lowercased()).inserted,
                          row.kind == "list" ? row.policy != nil && (!row.enabled || row.policy != "") :
                              row.policy == nil && row.compact == nil else { throw ZKeenError.invalid }
                }
                if row.enabled {
                    for entry in row.entries where !entry.contains(":") && seen.insert(entry).inserted { active.append(entry) }
                }
            }
            return active
        }
        func params(_ rows: [CatalogRow]) throws -> [String: Any] {
            guard try editable() != rows else { throw ZKeenError.changed }
            let active = try Self.projection(rows)
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rows))
            return ["catalog": json, "enabled": !active.isEmpty, "entries": active, "revision": revision]
        }
        static func review(_ preview: Plan, wanted: [CatalogRow]) throws -> Plan {
            let active = try projection(wanted)
            let changes = preview.changes
            guard preview.action == "public_routes", ZKeen.hex(preview.id,32), preview.message?.isEmpty == false,
                  preview.catalog == wanted, (4...5).contains(changes.count),
                  changes[0].name == "Раздавать маршруты", changes[0].afterFlag == !active.isEmpty,
                  changes[1].name == "Список адресов и доменов", changes[1].afterItems == active,
                  changes[2].name == "Объявляемые подсети", let routes = changes[2].afterItems,
                  routes.allSatisfy({ $0.contains("/") && !$0.hasSuffix("/0") }),
                  changes[3].name == "Записи и списки" else { throw ZKeenError.invalid }
            if changes.count == 5 {
                guard changes[4].name == "Без ответа DNS", let missed = changes[4].afterItems,
                      Set(missed).isSubset(of: Set(active)) else { throw ZKeenError.invalid }
            }
            return preview
        }
    }
}
