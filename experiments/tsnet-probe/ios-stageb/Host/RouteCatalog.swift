import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Only the active IPv4/domain projection crosses the tunnel boundary.
// Keep list names, disabled lists and IPv6 records local to the selected server.
struct H2TSiteList: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var entries: [String]
    var selected: Bool

    init(id: UUID = UUID(), name: String = "", entries: [String] = [], selected: Bool = false) {
        self.id = id
        self.name = name
        self.entries = entries
        self.selected = selected
    }

    var publishable: Bool { entries.contains { !$0.contains(":") } }

    var summary: String {
        let v6 = entries.filter { $0.contains(":") }.count
        let dns = entries.filter { !$0.contains("/") }.count
        return "Домены \(dns) · IPv4 \(entries.count - dns - v6) · IPv6 \(v6)"
    }
}

struct H2TCatalogError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

enum H2TRouteCatalog {
    static let key = "publicRouteCatalog.v1"
    static let capacity = 2048
    static let activeLimit = 1024
    static let maxBytes = capacity * 256

    static func restore(_ data: Data?, legacy: String) -> [H2TSiteList] {
        if let data, let rows = try? PropertyListDecoder().decode([H2TSiteList].self, from: data) {
            return rows
        }
        let entries = legacy.split(separator: ",").map(String.init)
        guard !entries.isEmpty else { return [] }
        // Stable identity until the first save, even during status polling.
        return [H2TSiteList(id: UUID(uuidString: "7AD4AB01-222F-4533-855F-7209236EF8AC")!,
                            name: "Мои маршруты", entries: entries, selected: true)]
    }

    static func parse(_ raw: String) throws -> [String] {
        guard raw.utf8.count <= maxBytes else { throw H2TCatalogError("Файл больше 512 КБ.") }
        var values = [String]()
        var seen = Set<String>()
        let lines = raw.split(omittingEmptySubsequences: false) { $0.isNewline }
        for (index, line) in lines.enumerated() {
            for field in line.split(separator: ",") {
                let text = field.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\u{FEFF}", with: "")
                    .replacingOccurrences(of: "\\.", with: ".")
                if text.isEmpty { continue }
                guard let value = entry(text) else {
                    throw H2TCatalogError("Строка \(index + 1): проверьте домен, публичный IP или начало подсети. Для IPv4 допустимы маски /14–/32.")
                }
                if seen.insert(value).inserted { values.append(value) }
                if values.count > capacity { throw H2TCatalogError("В списках можно сохранить до 2048 записей.") }
            }
        }
        guard !values.isEmpty else { throw H2TCatalogError("Добавьте хотя бы одну запись.") }
        return values
    }

    // Preserve IPv6 for TXT interchange. Reject ambiguous networks with host bits.
    private static func ipv6(_ raw: String) -> String? {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2, !raw.contains("."), !raw.utf8.contains(0) else { return nil }
        let suffix = parts.count == 2 ? String(parts[1]) : "128"
        guard let bits = Int(suffix), String(bits) == suffix, (24...128).contains(bits) else { return nil }
        var address = in6_addr()
        guard String(parts[0]).withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: address) { Array($0) }
        guard bytes[0] & 0xe0 == 0x20 else { return nil }
        for bit in bits..<128 where bytes[bit / 8] & (0x80 >> (bit % 8)) != 0 { return nil }
        let documentation: [UInt8] = [0x20, 0x01, 0x0d, 0xb8]
        guard (0..<min(bits, 32)).contains(where: {
            (bytes[$0 / 8] ^ documentation[$0 / 8]) & (0x80 >> ($0 % 8)) != 0
        }) else { return nil }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &output, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        return String(decoding: output.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) + "/\(bits)"
    }

    private static func entry(_ raw: String) -> String? {
        if raw.contains(":") { return ipv6(raw) }
        if raw.contains("/") || raw.allSatisfy({ $0.isNumber || $0 == "." }) {
            let cidr = raw.contains("/") ? raw : raw + "/32"
            return H2TWiFiRoutes.isPublicSite(cidr) ? cidr : nil
        }
        var name = (raw.last == "." ? String(raw.dropLast()) : raw).lowercased()
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." }) else { return nil }
        if !name.utf8.allSatisfy({ $0 < 128 }) {
            guard let encoded = URL(string: "https://" + name)?.host else { return nil }
            name = encoded
        }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.utf8.count <= 253, name.utf8.allSatisfy({ $0 < 128 }),
              labels.count > 1, let last = labels.last, last.contains(where: { $0.isLetter }),
              name != "ts.net", !name.hasSuffix(".ts.net"),
              !["local","localhost","lan","home","internal","invalid","arpa","onion","ts","test","example"].contains(String(last)),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }) else { return nil }
        return name
    }

    static func validate(_ rows: [H2TSiteList]) throws {
        var names = Set<String>()
        var count = 0
        for row in rows {
            guard !row.name.isEmpty, row.name.count <= 64,
                  row.name == row.name.trimmingCharacters(in: .whitespacesAndNewlines),
                  row.name.rangeOfCharacter(from: .controlCharacters) == nil,
                  names.insert(row.name.lowercased()).inserted else {
                throw H2TCatalogError("Дайте каждому списку уникальное имя длиной до 64 символов.")
            }
            count += row.entries.count
            guard count <= capacity else { throw H2TCatalogError("В списках можно сохранить до 2048 записей.") }
            guard !row.entries.isEmpty, row.entries.allSatisfy({ entry($0) == $0 }) else {
                throw H2TCatalogError("Проверьте записи в списке «\(row.name)».")
            }
        }
    }

    static func projection(_ rows: [H2TSiteList], enabled: Bool) throws -> String {
        try validate(rows)
        guard enabled else { return "" }
        var seen = Set<String>()
        var entries = [String]()
        for row in rows where row.selected {
            guard row.publishable else {
                throw H2TCatalogError("В списке «\(row.name)» только IPv6. Выберите список с доменами или IPv4.")
            }
            for value in row.entries where !value.contains(":") && seen.insert(value).inserted {
                entries.append(value)
            }
        }
        guard !entries.isEmpty else { throw H2TCatalogError("Выберите список для публикации.") }
        guard entries.count <= activeLimit else { throw H2TCatalogError("Включите до 1024 уникальных доменов и IPv4.") }
        return entries.joined(separator: ",")
    }
}

struct H2TSourceReply: Decodable {
    let ok: Bool
    let error: String?
    let siteCatalog: [H2TSourceList]?
}
struct H2TSourceList: Decodable, Identifiable {
    let key: String
    let name: String
    let domains: [String]
    let routes: [String]
    var id: String { key }

    // Looking up a subdomain or an IP inside a published network should
    // find its parent list even when the exact query isn't an entry.
    func matches(_ text: String) -> Bool {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return term.isEmpty || name.lowercased().contains(term) ||
            domains.contains { $0.contains(term) || term.hasSuffix("." + $0) } ||
            routes.contains { $0.contains(term) } ||
            H2TWiFiRoutes.matchedExternal(term, in: routes) != nil
    }

    // Go encodes a nil slice as null for lists containing only one type.
    private enum CodingKeys: String, CodingKey { case key, name, domains, routes }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        domains = try c.decodeIfPresent([String].self, forKey: .domains) ?? []
        routes = try c.decodeIfPresent([String].self, forKey: .routes) ?? []
    }
}
