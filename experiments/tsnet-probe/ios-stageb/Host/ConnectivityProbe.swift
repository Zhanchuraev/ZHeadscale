import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
import FoundationNetworking
#endif

struct H2TDiagnosticResult: Identifiable {
    let id: String
    let passed: Bool
    let detail: String
}

enum H2TProbeError: LocalizedError {
    case invalidResponse
    case http(Int)
    case resolution(String)
    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Сервис проверки не вернул действительный IP-адрес."
        case .http(let code): return "Сервис проверки вернул HTTP \(code)."
        case .resolution(let message): return message
        }
    }
}

enum H2TConnectivityProbe {
    static let ipv4URL = URL(string: "https://1.1.1.1/cdn-cgi/trace")!
    static let namedURL = URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!

    static func traceIP(_ data: Data) -> String? {
        guard let text = String(data: data, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("ip=") }) else { return nil }
        let ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        var v4 = in_addr()
        var v6 = in6_addr()
        guard inet_pton(AF_INET, ip, &v4) == 1 || inet_pton(AF_INET6, ip, &v6) == 1 else { return nil }
        return ip
    }

    static func publicIP(at url: URL) async throws -> String {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw H2TProbeError.invalidResponse }
        guard response.statusCode == 200 else { throw H2TProbeError.http(response.statusCode) }
        guard let ip = traceIP(data) else { throw H2TProbeError.invalidResponse }
        return ip
    }

    // Use the system resolver so this checks the DNS configuration seen by
    // other iPhone apps, rather than merely querying the embedded Go engine.
    static func resolve(_ hostname: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var result: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(hostname, nil, nil, &result)
                guard status == 0, let first = result else {
                    continuation.resume(throwing: H2TProbeError.resolution(String(cString: gai_strerror(status))))
                    return
                }
                defer { freeaddrinfo(first) }
                var addresses = Set<String>()
                var current: UnsafeMutablePointer<addrinfo>? = first
                while let item = current {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(item.pointee.ai_addr, item.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        addresses.insert(String(cString: host))
                    }
                    current = item.pointee.ai_next
                }
                continuation.resume(returning: addresses.sorted())
            }
        }
    }
}
