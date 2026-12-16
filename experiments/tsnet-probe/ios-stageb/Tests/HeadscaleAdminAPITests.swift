import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

final class AdminMockProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            var captured = request
            if captured.httpBody == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var body = Data()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
                captured.httpBody = body
            }
            let (status, data) = try Self.handler(captured)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type":"application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}

@main
struct HeadscaleAdminAPITests {
    static func main() async throws {
        for bad in ["http://example.test", "https://user:password@example.test", "https://example.test?key=secret", "https://example.test/#fragment", "https://example.test:0", "https://example.test:70000", "https://example.test/bad path"] {
            do { _ = try H2THeadscaleAdminAPI.validatedURL(bad); preconditionFailure("Unsafe URL accepted") }
            catch { }
        }
        let allowed = ["https://management.example.test", "https://vpn.example.test"]
        let registration = try H2THeadscaleAdminAPI.registrationID("https://vpn.example.test/register/hskey-authreq-test", allowedServers: allowed)
        precondition(registration == "hskey-authreq-test")
        let standardPort = try H2THeadscaleAdminAPI.registrationID("https://VPN.example.test:443/register/auth_123", allowedServers: allowed)
        precondition(standardPort == "auth_123")
        let customPort = try H2THeadscaleAdminAPI.registrationID("https://vpn.example.test:8080/register/auth-123", allowedServers: ["https://vpn.example.test:8080"])
        precondition(customPort == "auth-123")
        let raw = try H2THeadscaleAdminAPI.registrationID("  hskey-authreq-1_2_3-4\n", allowedServers: allowed)
        precondition(raw == "hskey-authreq-1_2_3-4")
        for bad in ["https://other.example.test/register/request", "http://vpn.example.test/register/request",
                    "https://vpn.example.test/register/request?secret=x", "https://vpn.example.test/wrong/request",
                    "https://vpn.example.test:9443/register/request", "https://vpn.example.test/register/",
                    "https://vpn.example.test/register/request%2Fextra", "foo\nbar", "request?token=x", "request/link"] {
            do { _ = try H2THeadscaleAdminAPI.registrationID(bad, allowedServers: allowed); preconditionFailure("Untrusted registration link accepted") } catch { }
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AdminMockProtocol.self]
        let session = URLSession(configuration: configuration)
        let api = try H2THeadscaleAdminAPI(server: "https://example.test", apiKey: "test-api-token", session: session)
        var received: URLRequest?
        var response = Data("{}".utf8)
        var status = 200
        AdminMockProtocol.handler = { request in
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-api-token")
            received = request
            return (status, response)
        }
        response = Data(#"{"nodes":[{"id":"42","name":"phone","givenName":"example-phone","ipAddresses":["100.101.102.10"],"online":true,"machineKey":"ignored","preAuthKey":{"key":"ignored"}}]}"#.utf8)
        let nodes = try await api.nodes()
        precondition(nodes.count == 1 && nodes[0].title == "example-phone" && nodes[0].id == "42")
        precondition(received?.url?.path == "/api/v1/node")
        response = Data(#"{"users":[{"id":"1","name":"example-user"}]}"#.utf8)
        let users = try await api.users()
        precondition(users.first?.title == "example-user")
        response = Data("{}".utf8)
        try await api.rename("42", to: "new-name")
        precondition(received?.httpMethod == "POST" && received?.url?.path == "/api/v1/node/42/rename/new-name")
        try await api.setTags("42", tags: ["tag:test"])
        precondition(received?.url?.path == "/api/v1/node/42/tags")
        let tags = try JSONSerialization.jsonObject(with: received!.httpBody!) as! [String:[String]]
        precondition(tags["tags"] == ["tag:test"])
        try await api.approveRoutes("42", routes: ["10.1.0.0/16"])
        precondition(received?.url?.path == "/api/v1/node/42/approve_routes")
        try await api.expire("42")
        precondition(received?.url?.path == "/api/v1/node/42/expire")
        try await api.delete("42")
        precondition(received?.httpMethod == "DELETE")
        try await api.approveRegistration(authID: "request-test", user: "example-user")
        let auth = try JSONSerialization.jsonObject(with: received!.httpBody!) as! [String:String]
        precondition(received?.url?.path == "/api/v1/auth/register" && auth["authId"] == "request-test" && auth["user"] == "example-user")
        for invalid in ["../bad", "abc", "+1", "0"] {
            do { try await api.expire(invalid); preconditionFailure("Invalid ID accepted") } catch { }
        }
        do { try await api.rename("42", to: "bad/name"); preconditionFailure("Invalid hostname accepted") } catch { }
        do { try await api.setTags("42", tags: ["plain"]); preconditionFailure("Invalid tag accepted") } catch { }
        do { try await api.setTags("42", tags: []); preconditionFailure("Empty tags accepted despite server constraint") } catch { }
        status = 401
        do { _ = try await api.nodes(); preconditionFailure("Unauthorized request succeeded") }
        catch { precondition(error.localizedDescription.contains("ключ API")) }
        status = 500
        response = Data(#"{"message":"test-api-token was rejected"}"#.utf8)
        do { _ = try await api.nodes(); preconditionFailure("Server error succeeded") }
        catch { precondition(!error.localizedDescription.contains("test-api-token")) }
        print("PASS: HTTPS validation, device/user decoding, 6 management request formats, invalid input, unauthorized handling, and credential redaction")
    }
}
