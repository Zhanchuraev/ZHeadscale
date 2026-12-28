import Foundation

// Keep these HTTP contracts independent from SwiftUI so CI can replay real
// panel response shapes without requiring access to a router or an account.
enum ZKeenError: Error, LocalizedError {
    case invalid, changed, expired, credentials, otp, throttled, forbidden, unavailable, oversized, pending, server(String)
    var errorDescription: String? {
        switch self {
        case .invalid: return "Панель вернула неподходящие данные. Проверьте адрес и версию."
        case .changed: return "Изменились сеть, устройство или файл. Обновите список."
        case .expired: return "Сеанс завершён. Войдите снова."
        case .credentials: return "Проверьте имя пользователя, пароль и код."
        case .otp: return "Введите код двухфакторной аутентификации."
        case .throttled: return "Слишком много попыток. Подождите перед повторным входом."
        case .forbidden: return "У этой учётной записи нет доступа к операции."
        case .unavailable: return "Панель не ответила. Проверьте VPN и адрес роутера."
        case .oversized: return "Превышен допустимый размер данных."
        case .pending: return "Результат не подтверждён. Перед повтором обновите состояние роутера."
        case .server(let code):
            switch code {
            case "usb_exists": return "Такое имя уже занято."
            case "usb_conflict": return "Этот объект используется для общего доступа."
            case "usb_full": return "На накопителе недостаточно места."
            case "usb_busy": return "Дождитесь окончания записи."
            case "usb_changed": return "Содержимое папки изменилось. Обновите список."
            case "usb_invalid": return "Проверьте имя и доступ к файлу."
            case "usb_trash_full": return "В корзине этой папки нет места."
            default: return "Панель отклонила запрос. Обновите данные и проверьте права."
            }
        }
    }
}

enum ZKeen {
    static func hex(_ value: String, _ count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func token(_ value: String) -> Bool {
        (32...128).contains(value.utf8.count) &&
            value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }

    static func supportsLocalTrial(_ version: String) -> Bool {
        let v = version.hasPrefix("v") ? String(version.dropFirst()) : version
        let parts = v.components(separatedBy: ".")
        guard parts.count == 3, parts.allSatisfy({ part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) } && Int(part) != nil
        }), let major = Int(parts[0]) else { return false }
        return major >= 7
    }

    struct Session: Decodable {
        let authenticated: Bool
        let configured: Bool?
        let role: String?
        let csrf: String
        let version: String?
    }
    struct Acknowledgement: Decodable { let ok: Bool }
    struct Problem: Decodable { let error: String?; let otp_required: Bool? }
    struct Dashboard: Decodable {
        struct Network: Decodable { let online: Bool?; let backend_state: String?; let version: String? }
        let panel_version: String?
        let tailscale: Network
    }
    struct Client: Decodable {
        let name, ip, mac, segment: String
        let online: Bool
        let wake: String?
    }
    struct Thermal: Decodable { let milli_c: Int? }
    struct Report: Decodable {
        let thermal: Thermal?
        let load1: Double?
        let client_version: String
        let memory_total, memory_available, route_count: Int
        let alerts: Int?
        let uptime: Int
        let exit_selected, exit_advertised, accept_routes, accept_dns: Bool
        let routes: [String]?
        let clients: [Client]?
        let client_count: Int?
        let clients_error: Bool?
        var degrees: Int? {
            guard let value = thermal?.milli_c, (-50000...200000).contains(value) else { return nil }
            return Int((Double(value) / 1000).rounded())
        }
        var memory: Int? {
            guard memory_total > 0, (0...memory_total).contains(memory_available) else { return nil }
            return Int((100 * (1 - Double(memory_available) / Double(memory_total))).rounded())
        }
    }
    struct Router: Decodable, Identifiable {
        let id, ip, name, status, role, version: String
        let online: Bool
        let report: Report?
        var title: String { name.isEmpty ? ip : name }
        var accessible: Bool {
            status == "ready" && report != nil && ["view","update","wake","manage","admin"].contains(role)
        }
        var canWake: Bool { online && accessible && ["wake","manage","admin"].contains(role) }
        var statusText: String {
            if !online { return "Не в сети" }
            if accessible { return "В сети" }
            return status == "locked" ? "Нет доступа" : "Нет ответа панели"
        }
    }
    struct Fleet: Decodable {
        let realm: String
        let origin: Router
        let peers: [Router]
        let truncated: Bool?
        enum CodingKeys: String, CodingKey { case realm, origin = "self", peers, truncated }
        var routers: [Router] { [origin] + peers }
        func verified(for panel: ZRouterEndpoint) throws -> Fleet {
            guard !realm.isEmpty, origin.id == panel.id, origin.ip == panel.ip,
                  peers.count <= 128, Set(routers.map(\.id)).count == routers.count,
                  Set(routers.map(\.ip)).count == routers.count,
                  routers.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 128 && ZRouterEndpoint.address($0.ip) }) else {
                throw ZKeenError.changed
            }
            return self
        }
    }
    struct ListItem: Decodable, Identifiable { let id, name, policy: String; let enabled, available: Bool }
    struct Network: Decodable {
        struct Settings: Decodable { let accept_dns, accept_routes: Bool }
        let settings: Settings
        let lists: [ListItem]?
        let access: GroupAccess?
        let devices: [LANDevice]?
    }
    struct Trial: Decodable {
        let id: String
        let owner, failed: Bool
        let seconds: Int
        let action: String?
        func matches(_ issued: Trial?) -> Bool {
            guard let issued, owner, !failed, issued.owner, !issued.failed, (1...120).contains(seconds),
                  ZKeen.hex(id, 32), issued.id == id, let action, issued.action == action else { return false }
            return ["settings", "list", "policy"].contains(action)
        }
    }
    struct Control: Decodable {
        let source, revision: String
        let pending: Trial?
        let network: Network
    }
    struct Operation: Decodable {
        let id, state: String
        let trial: Trial?
        private enum Keys: String, CodingKey { case id, state, result }
        private struct Receipt: Decodable { let ok: Bool; let pending: Trial? }
        init(from decoder: Decoder) throws {
            let item = try decoder.container(keyedBy: Keys.self)
            id = try item.decode(String.self, forKey: .id)
            state = try item.decode(String.self, forKey: .state)
            let result = try? item.decode(Receipt.self, forKey: .result)
            trial = state == "done" && result?.ok == true ? result?.pending : nil
        }
    }
    struct Plan: Decodable, Identifiable {
        struct Change: Decodable {
            let name, before, after: String
            let afterItems: [String]?
            let afterFlag: Bool?
            enum Key: String, CodingKey { case name, before, after }
            init(from decoder: Decoder) throws {
                let obj = try decoder.container(keyedBy: Key.self)
                func value(_ key: Key) throws -> String {
                    if let flag = try? obj.decode(Bool.self, forKey: key) { return flag ? "Вкл." : "Выкл." }
                    if let values = try? obj.decode([String].self, forKey: key) {
                        return values.isEmpty ? "—" : values.joined(separator: ", ")
                    }
                    return try obj.decode(String.self, forKey: key)
                }
                name = try obj.decode(String.self, forKey: .name)
                afterItems = try? obj.decode([String].self, forKey: .after)
                afterFlag = try? obj.decode(Bool.self, forKey: .after)
                before = try value(.before)
                after = try value(.after)
            }
        }
        let id, action: String
        let message: String?
        let changes: [Change]
        let catalog: [CatalogRow]?
        func checked(_ expected: String) throws -> Plan {
            guard ["wake", "fleet-wake", "fleet-control"].contains(expected),
                  action == expected, ZKeen.hex(id, 32), message?.isEmpty == false, changes.count <= 64,
                  action == "wake" || !changes.isEmpty else { throw ZKeenError.invalid }
            return self
        }
    }

    struct Disk: Decodable, Identifiable { let id, name, base: String }
    struct Entry: Decodable {
        let name, stamp: String
        let dir: Bool
        let size: Int64
        let modified: Int64?
        let partial: Bool?
        let id: String?
        func named(_ path: String) -> Entry {
            Entry(name: path, stamp: stamp, dir: dir, size: size, modified: modified, partial: partial, id: id)
        }
    }
    struct Trash: Decodable {
        let entries: [Entry]
        private struct Item: Decodable {
            let item: Entry?
            enum Key: String, CodingKey { case partial }
            init(from decoder: Decoder) throws {
                let obj = try decoder.container(keyedBy: Key.self)
                if try obj.decodeIfPresent(Bool.self, forKey: .partial) == true {
                    item = nil  // A checkpoint is not a restorable file.
                } else {
                    item = try Entry(from: decoder)
                }
            }
        }
        enum Key: String, CodingKey { case entries }
        init(from decoder: Decoder) throws {
            let obj = try decoder.container(keyedBy: Key.self)
            let rows = try obj.decode([Item].self, forKey: .entries)
            let items = rows.compactMap { $0.item }
            guard Set(items.map { $0.stamp }).count == items.count else { throw ZKeenError.invalid }
            entries = items
        }
    }
    struct Folder: Decodable {
        let volumes: [Disk]?
        let directory_stamp: String?
        let path: String
        let entries: [Entry]
        let free: UInt64?
        let offset, next: Int
        let truncated, setup: Bool

        func checked(_ disk: String, _ requested: String, _ page: Int) throws -> Folder {
            let disks = volumes ?? []
            guard page == offset, (0...(1 << 20)).contains(offset), offset % 128 == 0,
                  !truncated || next == offset + 128, disks.count <= 128,
                  Set(disks.map(\.id)).count == disks.count,
                  disks.allSatisfy({ ZKeen.hex($0.id, 64) && ZKeen.safePath($0.base) }),
                  entries.count <= 128, entries.allSatisfy({ ZKeen.validName($0.name) && ZKeen.hex($0.stamp, 64) && $0.size >= 0 }),
                  Set(entries.map(\.stamp)).count == entries.count, ZKeen.safePath(path) else { throw ZKeenError.invalid }
            if disk.isEmpty {
                guard path.isEmpty && entries.isEmpty else { throw ZKeenError.invalid }
            } else {
                guard let volume = disks.first(where: { $0.id == disk }),
                      path == (requested.isEmpty ? volume.base : requested),
                      volume.base.isEmpty || path == volume.base || path.hasPrefix(volume.base + "/") else { throw ZKeenError.changed }
            }
            return self
        }
    }
    static func validName(_ s: String) -> Bool {
        let lower = s.lowercased()
        let reserved = ["lost+found", "$recycle.bin", "system volume information", "entware", "opkg", "opt",
                        "tailscale-panel", "tailscalekeen", "tailscaled.state", "tailscale", "xray", "xkeen", "zerotier-one",
                        "id_rsa", "id_ed25519", "authorized_keys", "shadow", "passwd", "credentials", "credentials.json",
                        "auth.json", "wp-config.php"]
        let denied = ["pem", "key", "p12", "pfx", "ovpn", "conf", "dpapi", "kdbx", "env", "jks", "ppk",
                      "sql", "sqlite", "sqlite3", "db", "bak", "php", "asp", "aspx", "cgi", "sh"]
        return !reserved.contains(lower) && !denied.contains((lower as NSString).pathExtension) && !s.isEmpty && s.utf8.count <= 255 && !s.hasPrefix(".") && !s.hasSuffix(".") &&
        s.trimmingCharacters(in: .whitespacesAndNewlines) == s && !s.contains(where: { "/\\:".contains($0) }) &&
        s.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control && $0.properties.generalCategory != .format }
    }
    static func safePath(_ path: String) -> Bool {
        if path.isEmpty { return true }
        let parts = path.components(separatedBy: "/")
        return path.utf8.count <= 2048 && parts.count <= 32 && parts.allSatisfy(validName)
    }
    static func join(_ folder: String, _ name: String) throws -> String {
        let item = folder.isEmpty ? name : folder + "/" + name
        guard validName(name), safePath(item) else { throw ZKeenError.server("usb_invalid") }
        return item
    }
    static func target(_ panel: ZRouterEndpoint, _ path: String, query: [String: String] = [:]) throws -> URL {
        let paths = ["session","login","logout","fleet","dashboard","fleet-read","route-sync","fleet-control","fleet-decision",
                     "monitor/history","public-routes","actions/plan","actions/apply","actions/cancel","usb-manager","share-usb-prepare","usb-download","usb-upload"]
        guard paths.contains(path) || path.hasPrefix("jobs/") && hex(String(path.dropFirst(5)), 24),
              var parts = URLComponents(url: panel.url, resolvingAgainstBaseURL: false) else { throw ZKeenError.invalid }
        parts.path = "/api/" + path
        parts.fragment = nil
        parts.queryItems = query.isEmpty ? nil : query.keys.sorted().map { URLQueryItem(name: $0, value: query[$0]) }
        if let encoded = parts.percentEncodedQuery {
            // net/url treats plus as a space and raw semicolons as invalid.
            parts.percentEncodedQuery = encoded.replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: ";", with: "%3B")
        }
        guard let url = parts.url, panel.permits(url), url.absoluteString.utf8.count < 8192 else { throw ZKeenError.invalid }
        return url
    }
}

#if os(iOS)
private final class ZKeenTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

@MainActor
final class ZKeenClient {
    let endpoint: ZRouterEndpoint
    private let session: URLSession
    private let live: @MainActor () -> Bool
    private var csrf = ""
    private var cookie = ""
    private var closed = false
    private(set) var role = ""
    var signedIn: Bool { !role.isEmpty && !closed }

    init(endpoint: ZRouterEndpoint, live: @escaping @MainActor () -> Bool) {
        self.endpoint = endpoint
        self.live = live
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 1800
        config.httpMaximumConnectionsPerHost = 3
        session = URLSession(configuration: config, delegate: ZKeenTransport(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }
    private func check() throws {
        try Task.checkCancellation()
        guard !closed && live() else { throw ZKeenError.changed }
    }

    private func request(_ path: String, _ body: [String: Any]? = nil, query: [String: String] = [:]) throws -> URLRequest {
        try check()
        let url = try ZKeen.target(endpoint, path, query: query)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if path != "session" {
            guard path == "login" || signedIn, ZKeen.token(cookie), ZKeen.token(csrf) else { throw ZKeenError.expired }
            req.setValue("ts_panel=" + cookie, forHTTPHeaderField: "Cookie")
        }
        if body != nil || path == "usb-upload" {
            req.httpMethod = "POST"
            req.setValue("http://\(endpoint.ip):\(endpoint.port)", forHTTPHeaderField: "Origin")
            req.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
        }
        if path == "actions/plan", (req.httpBody?.count ?? 0) > 1024 * 1024 { throw ZKeenError.oversized }
        if path == "dashboard" { req.setValue("summary", forHTTPHeaderField: "X-Panel-Jobs") }
        return req
    }

    private nonisolated static func read(_ session: URLSession, _ req: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: req)
        let limit = 2 * 1024 * 1024
        guard response.expectedContentLength <= limit else { bytes.task.cancel(); throw ZKeenError.oversized }
        var body = Data()
        for try await byte in bytes {
            guard body.count < limit else { bytes.task.cancel(); throw ZKeenError.oversized }
            body.append(byte)
        }
        return (body, response)
    }

    private func validate(_ response: URLResponse, _ req: URLRequest, _ data: Data?) throws -> HTTPURLResponse {
        try check()
        guard let http = response as? HTTPURLResponse, http.url == req.url, endpoint.permits(http.url) else {
            throw ZKeenError.invalid
        }
        if http.statusCode == 401 {
            if req.url?.path == "/api/login" {
                let info = data.flatMap { try? JSONDecoder().decode(ZKeen.Problem.self, from: $0) }
                if info?.otp_required == true { throw ZKeenError.otp }
                throw ZKeenError.credentials
            }
            role = ""
            cookie = ""
            csrf = ""
            throw ZKeenError.expired
        }
        if http.statusCode == 429 {
            if req.url?.path == "/api/login" { throw ZKeenError.throttled }
            throw ZKeenError.server("usb_busy")
        }
        if http.statusCode != 200 {
            if let data, let problem = try? JSONDecoder().decode(ZKeen.Problem.self, from: data),
               let code = problem.error, code.hasPrefix("usb_") { throw ZKeenError.server(code) }
            if http.statusCode == 403 { throw ZKeenError.forbidden }
            throw http.statusCode >= 500 ? ZKeenError.pending : ZKeenError.server("")
        }
        return http
    }

    func read<T: Decodable>(_ path: String, _ body: [String: Any]? = nil, query: [String: String] = [:]) async throws -> T {
        let req = try request(path, body, query: query)
        let (data, response) = try await Self.read(session, req)
        let http = try validate(response, req, data)
        guard http.mimeType == "application/json", let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            throw ZKeenError.invalid
        }
        // A later panel may add per-list options that this build cannot
        // preserve. Do not let Codable drop such fields during a rewrite.
        if path == "public-routes" || (decoded as? ZKeen.Plan)?.action == "public_routes" {
            try ZKeen.Catalog.validateFields(data)
        }
        if path == "session" || path == "login" {
            guard let state = decoded as? ZKeen.Session, ZKeen.token(state.csrf),
                  let header = http.value(forHTTPHeaderField: "Set-Cookie"),
                  let field = header.split(separator: ";").first, field.hasPrefix("ts_panel=") else { throw ZKeenError.invalid }
            let value = String(field.dropFirst("ts_panel=".count))
            guard ZKeen.token(value), path != "login" || value != cookie else { throw ZKeenError.invalid }
            csrf = state.csrf
            cookie = value
        }
        return decoded
    }

    // A redirect or connection error could leave a write in an uncertain
    // state, so none of the control calls are retried automatically.
    // Only send credentials after the signed-out endpoint answers the
    // panel-specific session handshake. Both tokens rotate at sign-in.
    func login(_ name: String, _ password: String, _ otp: String) async throws {
        guard !signedIn else { throw ZKeenError.invalid }
        let guest: ZKeen.Session = try await read("session")
        guard !guest.authenticated, guest.configured == true, guest.version?.isEmpty == false else { throw ZKeenError.invalid }
        var values = ["username": name, "password": password]
        if !otp.isEmpty { values["otp"] = otp }
        let user: ZKeen.Session = try await read("login", values)
        guard user.authenticated, let rights = user.role, ["owner","admin","viewer"].contains(rights) else {
            throw ZKeenError.credentials
        }
        role = rights
    }

    func close() {
        guard !closed else { return }
        let logout: URLRequest? = signedIn && live() ? (try? request("logout", [:])) : nil
        closed = true
        role = ""
        cookie = ""
        csrf = ""
        session.invalidateAndCancel()
        if var req = logout {
            req.timeoutInterval = 5
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            let logoutSession = URLSession(configuration: config, delegate: ZKeenTransport(), delegateQueue: nil)
            logoutSession.dataTask(with: req) { _, _, _ in logoutSession.finishTasksAndInvalidate() }.resume()
        }
    }

    func upload(_ url: URL, volume: String, folder: String, space: UInt64?) async throws {
        guard url.isFileURL, ZKeen.validName(url.lastPathComponent) else { throw ZKeenError.server("usb_invalid") }
        let acquired = url.startAccessingSecurityScopedResource()
        defer { if acquired { url.stopAccessingSecurityScopedResource() } }
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink != true, let size = attrs.fileSize,
              (0...2_147_483_648).contains(size) else { throw ZKeenError.oversized }
        if let space, UInt64(size) > space { throw ZKeenError.server("usb_full") }
        var req = try request("usb-upload", query: ["volume": volume, "path": folder, "name": url.lastPathComponent, "size": String(size)])
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(size), forHTTPHeaderField: "Content-Length")
        let (data, response) = try await session.upload(for: req, fromFile: url)
        _ = try validate(response, req, data)
        guard (try? JSONDecoder().decode(ZKeen.Acknowledgement.self, from: data))?.ok == true else { throw ZKeenError.pending }
    }

    func download(_ entry: ZKeen.Entry, volume: String, folder: String) async throws -> URL {
        let path = try ZKeen.join(folder, entry.name)
        guard !entry.dir, (0...2_147_483_648).contains(entry.size), ZKeen.hex(entry.stamp,64) else { throw ZKeenError.oversized }
        let req = try request("usb-download", query: ["volume": volume, "path": path, "stamp": entry.stamp])
        let (temp, response) = try await session.download(for: req)
        defer { try? FileManager.default.removeItem(at: temp) }
        let http = try validate(response, req, nil)
        guard http.mimeType == "application/octet-stream",
              http.value(forHTTPHeaderField: "ETag") == "\"\(entry.stamp)\"",
              http.expectedContentLength == entry.size, try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize == Int(entry.size) else {
            throw ZKeenError.changed
        }
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let file = folderURL.appendingPathComponent(entry.name, isDirectory: false)
        do {
            try FileManager.default.moveItem(at: temp, to: file)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: file.path)
            return file
        } catch {
            try? FileManager.default.removeItem(at: folderURL)
            throw error
        }
    }
}
#endif
