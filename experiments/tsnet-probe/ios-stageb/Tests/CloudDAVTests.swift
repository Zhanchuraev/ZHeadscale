import Foundation

@main
struct CloudDAVTests {
    static func main() async throws {
        for address in ["http://dav.invalid", "https://guest@dav.invalid/", "https://dav.invalid:0/",
                        "https://dav.invalid:65536/", "https://dav.invalid/?secret",
                        "https://dav.invalid/#a", "https://dav.invalid/a/%2e%2e",
                        "https://dav.invalid/%2f", "https://dav.invalid/%252f"] {
            let item = try? ZCloudProfile(address: address, login: "tester", password: "example")
            precondition(item == nil, "invalid origin was accepted")
        }
        let profile = try ZCloudProfile(address: "https://dav.invalid:8443/path/", login: "tester", password: "example")
        let other = try ZCloudProfile(address: profile.root.absoluteString, login: "other", password: "example")
        precondition(profile.scope != other.scope && profile.since == nil && !profile.cellular)
        let data = Data("image".utf8)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fingerprint = try ZPhotoDAV.fingerprint(tmp)
        precondition(fingerprint.digest == ZCloudProfile.hash("image") && fingerprint.size == 5)

        for result in ["success", "conflict", "duplicate", "redirect", "denied", "space"] {
            var methods = [String]()
            var created = false
            var moved = false
            var upload: URL?
            let client = ZPhotoDAV(profile) { req, local in
                let url = req.url!
                precondition(url.host == "dav.invalid" && url.port == 8443 && url.scheme == "https")
                precondition(url.path.hasPrefix("/path"))
                precondition(req.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
                let method = req.httpMethod!
                methods.append(method)
                var status = 200
                switch method {
                case "PROPFIND":
                    precondition(req.value(forHTTPHeaderField: "Depth") == "0")
                    if result == "redirect" { status = 302 }
                    else if result == "denied" { status = 401 }
                    else { status = (url == profile.root || created) ? 207 : 404 }
                case "MKCOL":
                    created = true
                    status = 201
                case "HEAD":
                    if url == upload { status = 200 }
                    else {
                        precondition(url.lastPathComponent == fingerprint.digest + ".jpg")
                        status = (moved || result == "duplicate") ? 200 : 404
                    }
                case "PUT":
                    precondition(url.lastPathComponent.hasSuffix(".part") && local == tmp)
                    precondition(req.value(forHTTPHeaderField: "If-None-Match") == "*")
                    upload = url
                    status = result == "space" ? 507 : 201
                case "MOVE":
                    precondition(url == upload && req.value(forHTTPHeaderField: "Overwrite") == "F")
                    let target = URL(string: req.value(forHTTPHeaderField: "Destination")!)!
                    precondition(target.lastPathComponent == fingerprint.digest + ".jpg")
                    precondition(target.deletingLastPathComponent() == url.deletingLastPathComponent())
                    moved = result != "conflict"
                    status = moved ? 201 : 412
                case "DELETE":
                    precondition(url == upload && !moved)
                    status = 204
                default: preconditionFailure("unexpected method")
                }
                return HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Length":"5"])!
            }
            do {
                try await client.check()
                try await client.prepare()
                let n = try await client.upload(tmp, ext: "jpg")
                precondition(n == data.count && result == "success")
                precondition(methods == ["PROPFIND","PROPFIND","MKCOL","PROPFIND","HEAD","PUT","HEAD","MOVE","HEAD"])
            } catch let error as ZCloudFailure {
                switch result {
                case "redirect": precondition(error == .endpoint && methods == ["PROPFIND"])
                case "denied": precondition(error == .access && methods == ["PROPFIND"])
                case "conflict": precondition(error == .conflict && methods.last == "DELETE")
                case "space": precondition(error == .space && methods.last == "PUT")
                case "duplicate": precondition(error == .duplicate && !methods.contains("PUT"))
                default: throw error
                }
            }
        }
        print("Cloud WebDAV checks passed")
    }
}
