import Foundation
import CryptoKit

enum ZCloudFailure: String, Error {
    case address, login, password, keychain, permission, endpoint, access, space
    case duplicate, offline, photo, storage, conflict, unavailable, oversized, cancelled
}

struct ZCloudProfile: Codable, Equatable {
    let root: URL
    let login: String
    let password: String
    var cellular: Bool = false
    var since: Date?

    init(address: String, login: String, password: String, cellular: Bool = false) throws {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 1024, !input.contains("\\"),
              !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let u = URLComponents(string: input), u.scheme?.lowercased() == "https",
              let host = u.host, !host.isEmpty, u.user == nil, u.password == nil,
              u.query == nil, u.fragment == nil, (1...65535).contains(u.port ?? 443),
              !(u.percentEncodedHost ?? "").contains("%"),
              let root = u.url else { throw ZCloudFailure.address }
        for item in u.percentEncodedPath.split(separator: "/") {
            guard let part = String(item).removingPercentEncoding,
                  part != ".", part != "..", !part.contains("/"), !part.contains("\\"),
                  !part.contains("%"), !part.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw ZCloudFailure.address }
        }
        guard !login.isEmpty, login.utf8.count <= 128, !login.contains(":"),
              login == login.trimmingCharacters(in: .whitespacesAndNewlines),
              !login.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ZCloudFailure.login }
        guard !password.isEmpty, password.utf8.count <= 1024,
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw ZCloudFailure.password }
        self.root = root.hasDirectoryPath ? root : root.appendingPathComponent("", isDirectory: true)
        self.login = login
        self.password = password
        self.cellular = cellular
    }

    var scope: String { Self.hash(root.absoluteString + "\n" + login) }
    static func hash(_ text: String) -> String {
        hex(SHA256.hash(data: Data(text.utf8)))
    }
    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

private final class ZCloudGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ZPhotoDAV {
    static let maxBytes = 256 * 1024 * 1024
    typealias Sender = (URLRequest, URL?) async throws -> HTTPURLResponse
    let profile: ZCloudProfile
    private let send: Sender
    private let session: URLSession?
    private var folder: URL { profile.root.appendingPathComponent("ZHeadscale Photos", isDirectory: true) }

    init(_ profile: ZCloudProfile, send: Sender? = nil) {
        self.profile = profile
        if let send {
            self.send = send
            self.session = nil
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = profile.cellular
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 40
        config.timeoutIntervalForResource = 600
        config.httpMaximumConnectionsPerHost = 1
        let transport = URLSession(configuration: config, delegate: ZCloudGuard(), delegateQueue: nil)
        self.session = transport
        self.send = { request, file in
            let response: URLResponse
            if let file {
                response = try await transport.upload(for: request, fromFile: file).1
            } else {
                // All requests except PUT return only a status or a single DAV resource.
                response = try await transport.data(for: request).1
            }
            guard let http = response as? HTTPURLResponse else { throw ZCloudFailure.endpoint }
            return http
        }
    }

    func close() { session?.invalidateAndCancel() }

    private func request(_ method: String, _ url: URL, file: URL? = nil, to target: URL? = nil) async throws -> HTTPURLResponse {
        try Task.checkCancellation()
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Basic " + Data((profile.login + ":" + profile.password).utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if method == "PROPFIND" { req.setValue("0", forHTTPHeaderField: "Depth") }
        if file != nil {
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            req.setValue("*", forHTTPHeaderField: "If-None-Match")
        }
        if let target {
            req.setValue(target.absoluteString, forHTTPHeaderField: "Destination")
            req.setValue("F", forHTTPHeaderField: "Overwrite")
        }
        let result = try await send(req, file)
        switch result.statusCode {
        case 401, 403: throw ZCloudFailure.access
        case 413, 507: throw ZCloudFailure.space
        case 300..<400: throw ZCloudFailure.endpoint
        default: return result
        }
    }

    func check() async throws {
        guard try await request("PROPFIND", profile.root).statusCode == 207 else { throw ZCloudFailure.endpoint }
    }

    func prepare() async throws {
        let reply = try await request("PROPFIND", folder)
        if reply.statusCode == 207 { return }
        guard reply.statusCode == 404 else { throw ZCloudFailure.endpoint }
        let created = try await request("MKCOL", folder)
        guard created.statusCode == 201 || created.statusCode == 405,
              try await request("PROPFIND", folder).statusCode == 207 else { throw ZCloudFailure.endpoint }
    }

    static func fingerprint(_ file: URL) throws -> (digest: String, size: Int) {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hash = SHA256()
        var size = 0
        while let chunk = try h.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            size += chunk.count
            guard size <= maxBytes else { throw ZCloudFailure.oversized }
            hash.update(data: chunk)
        }
        guard size > 0 else { throw ZCloudFailure.photo }
        return (ZCloudProfile.hex(hash.finalize()), size)
    }

    // Never PUT to the final name. A fresh staging object and Overwrite: F
    // also protect concurrent uploads from another phone using this account.
    func upload(_ file: URL, ext: String) async throws -> Int {
        guard (1...10).contains(ext.utf8.count),
              ext.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) })
        else { throw ZCloudFailure.photo }
        let (digest, size) = try Self.fingerprint(file)
        let final = folder.appendingPathComponent(digest + "." + ext)
        let probe = try await request("HEAD", final)
        if probe.statusCode == 200 {
            guard probe.expectedContentLength == Int64(size) else { throw ZCloudFailure.conflict }
            // A matching name is a reason to skip, not proof of a successful upload.
            throw ZCloudFailure.duplicate
        }
        guard probe.statusCode == 404 else { throw ZCloudFailure.endpoint }
        let tmp = folder.appendingPathComponent("upload-" + UUID().uuidString.lowercased() + ".part")
        guard try await request("PUT", tmp, file: file).statusCode == 201 else { throw ZCloudFailure.unavailable }
        do {
            let staged = try await request("HEAD", tmp)
            guard staged.statusCode == 200, staged.expectedContentLength == Int64(size) else {
                throw ZCloudFailure.conflict
            }
            let moved = try await request("MOVE", tmp, to: final)
            if moved.statusCode == 412 { throw ZCloudFailure.conflict }
            guard moved.statusCode == 201 else { throw ZCloudFailure.unavailable }
        } catch {
            // Only our successfully created random temporary object is eligible.
            _ = try? await request("DELETE", tmp)
            throw error
        }
        let check = try await request("HEAD", final)
        guard check.statusCode == 200, check.expectedContentLength == Int64(size) else { throw ZCloudFailure.conflict }
        return size
    }
}
