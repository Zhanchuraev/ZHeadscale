import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct H2TAdminUser: Decodable, Identifiable, Equatable {
    let id: String
    let name: String?
    let displayName: String?
    var title: String { displayName.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? id }
}

struct H2TAdminNode: Decodable, Identifiable, Equatable {
    let id: String
    let name: String?
    let givenName: String?
    let ipAddresses: [String]?
    let user: H2TAdminUser?
    let online: Bool?
    let lastSeen: String?
    let expiry: String?
    let createdAt: String?
    let approvedRoutes: [String]?
    let availableRoutes: [String]?
    let tags: [String]?
    var title: String { givenName.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? id }
}

private struct H2TAdminNodes: Decodable { let nodes: [H2TAdminNode]? }
private struct H2TAdminUsers: Decodable { let users: [H2TAdminUser]? }
private struct H2TAdminMessage: Decodable { let message: String? }

struct H2TAdminAPIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// Admin credentials must never follow a redirect, even to another HTTPS URL.
private final class H2TAdminNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class H2THeadscaleAdminAPI {
    let baseURL: URL
    private let apiKey: String
    private let session: URLSession

    static func validatedURL(_ raw: String) throws -> URL {
        let address = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let url = URL(string: address), url.port.map({ (1...65535).contains($0) }) ?? true,
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw H2TAdminAPIError(message: "Укажите HTTPS-адрес управления без логина, пароля и параметров.")
        }
        return url
    }

    static func registrationID(_ raw: String, allowedServers: [String]) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let id: String
        if value.contains("://") {
            guard let url = try? validatedURL(value),
                  allowedServers.contains(where: { source in
                      guard let allowed = try? validatedURL(source) else { return false }
                      return allowed.host?.lowercased() == url.host?.lowercased()
                          && (allowed.port ?? 443) == (url.port ?? 443)
                  }), let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  parts.percentEncodedPath.hasPrefix("/register/") else {
                throw H2TAdminAPIError(message: "Используйте ссылку регистрации с настроенного сервера Headscale.")
            }
            id = String(parts.percentEncodedPath.dropFirst("/register/".count))
        } else {
            id = value
        }
        let allowedCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        guard !id.isEmpty, id.rangeOfCharacter(from: allowedCharacters.inverted) == nil else {
            throw H2TAdminAPIError(message: "Вставьте ссылку регистрации или идентификатор запроса устройства.")
        }
        return id
    }

    init(server: String, apiKey: String, session: URLSession? = nil) throws {
        baseURL = try Self.validatedURL(server)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw H2TAdminAPIError(message: "Укажите действительный ключ API администратора.")
        }
        self.apiKey = key
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpShouldSetCookies = false
            configuration.timeoutIntervalForRequest = 15
            configuration.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: configuration, delegate: H2TAdminNoRedirect(), delegateQueue: nil)
        }
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ method: String, _ path: [String], body: [String: Any]? = nil) async throws -> Data {
        var url = baseURL
        for component in ["api", "v1"] + path { url.appendPathComponent(component) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("Bearer " + apiKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw H2TAdminAPIError(message: "Сервер вернул некорректный ответ.") }
        guard (200..<300).contains(response.statusCode) else {
            let message: String
            switch response.statusCode {
            case 401: message = "Сервер отклонил ключ API администратора или срок его действия истёк."
            case 403: message = "У ключа API нет прав на это действие."
            case 404: message = "Сервер не нашёл устройство или интерфейс управления. Проверьте адрес."
            case 300..<400: message = "Сервер перенаправил запрос. Укажите конечный HTTPS-адрес управления."
            default:
                let detail = (try? JSONDecoder().decode(H2TAdminMessage.self, from: data).message) ?? "Не удалось выполнить запрос управления."
                message = "HTTP \(response.statusCode): " + String(detail.replacingOccurrences(of: apiKey, with: "[redacted]").prefix(300))
            }
            throw H2TAdminAPIError(message: message)
        }
        return data
    }

    func nodes() async throws -> [H2TAdminNode] {
        let data = try await request("GET", ["node"])
        return try JSONDecoder().decode(H2TAdminNodes.self, from: data).nodes ?? []
    }
    func users() async throws -> [H2TAdminUser] {
        let data = try await request("GET", ["user"])
        return try JSONDecoder().decode(H2TAdminUsers.self, from: data).users ?? []
    }
    private func nodeID(_ id: String) throws -> String {
        guard let number = UInt64(id), number > 0, String(number) == id else { throw H2TAdminAPIError(message: "Недействительный идентификатор устройства.") }
        return id
    }
    func rename(_ id: String, to name: String) async throws {
        guard name.range(of: "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$", options: .regularExpression) != nil else {
            throw H2TAdminAPIError(message: "Имя узла должно содержать 1–63 буквы латиницы, цифры или дефиса. Первый и последний символы должны быть буквой или цифрой.")
        }
        _ = try await request("POST", ["node", try nodeID(id), "rename", name])
    }
    func setTags(_ id: String, tags: [String]) async throws {
        guard !tags.isEmpty, tags.allSatisfy({ $0.range(of: "^tag:[a-zA-Z][a-zA-Z0-9-]*$", options: .regularExpression) != nil }) else {
            throw H2TAdminAPIError(message: "Добавьте хотя бы один разрешённый тег в формате tag:name. Этот сервер не позволяет удалить все теги устройства.")
        }
        _ = try await request("POST", ["node", try nodeID(id), "tags"], body: ["tags": tags])
    }
    func approveRoutes(_ id: String, routes: [String]) async throws {
        _ = try await request("POST", ["node", try nodeID(id), "approve_routes"], body: ["routes": routes])
    }
    func expire(_ id: String) async throws {
        _ = try await request("POST", ["node", try nodeID(id), "expire"])
    }
    func delete(_ id: String) async throws {
        _ = try await request("DELETE", ["node", try nodeID(id)])
    }
    func approveRegistration(authID: String, user: String) async throws {
        guard !authID.isEmpty, !user.isEmpty else { throw H2TAdminAPIError(message: "Выберите пользователя и введите запрос регистрации.") }
        _ = try await request("POST", ["auth", "register"], body: ["authId": authID, "user": user])
    }
}
