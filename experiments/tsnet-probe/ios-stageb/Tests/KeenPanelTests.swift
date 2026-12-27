import Foundation

@main
enum KeenPanelTests {
    static func decode<T: Decodable>(_ input: [String: Any]) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: input))
    }

    static func main() throws {
        let peer = H2TDevice(id: "peer", name: "Test", dnsName: "router.example.test", ips: ["100.64.0.2"],
                             os: "linux", online: true, exitNodeOption: false, exitNode: false,
                             selfDevice: false, rxBytes: 0, txBytes: 0, relay: "", directAddress: "")
        let panel = ZRouterEndpoint(device: peer, port: "8092", server: "example", owner: "100.64.0.1", page: .files)!
        let path = try ZKeen.target(panel, "usb-download", query: ["path": "folder/a+b;1.txt"])
        precondition(path.host == "100.64.0.2" && path.path == "/api/usb-download" && path.fragment == nil)
        precondition(path.absoluteString.contains("a%2Bb%3B1.txt"))
        for bad in ["../dashboard","jobs/../api","//example.test","token","jobs/" + String(repeating: "a", count: 25)] {
            precondition((try? ZKeen.target(panel, bad)) == nil)
        }
        let sid = String(repeating: "a", count: 32)
        precondition(ZKeen.token(sid) && !ZKeen.token(sid + ";") && !ZKeen.token("x"))
        let setup: ZKeen.Session = try decode(["authenticated": false, "configured": true, "csrf": sid, "version": "test"])
        precondition(!setup.authenticated && setup.configured == true)
        let plan: ZKeen.Plan = try decode(["id": sid, "action": "settings", "message": "Test",
            "changes": [["name": "DNS", "before": true, "after": false]]])
        let preview = try plan.checked("settings")
        precondition(preview.changes[0].before == "Вкл." && preview.changes[0].after == "Выкл.")
        precondition((try? plan.checked("wake")) == nil)
        let report: [String: Any] = ["thermal": ["milli_c": 51300], "uptime": 30, "client_version": "test", "route_count": 1,
            "accept_routes": true, "accept_dns": false, "exit_advertised": false, "exit_selected": false,
            "memory_total": 400, "memory_available": 100]
        let origin: [String: Any] = ["id": "peer", "ip": "100.64.0.2", "name": "Test", "status": "ready", "role": "wake",
            "version": "test", "online": true, "report": report]
        let fleet: ZKeen.Fleet = try decode(["self": origin, "peers": [], "realm": "test"])
        let node = try fleet.verified(for: panel).origin
        precondition(node.canWake && node.report?.memory == 75 && node.report?.degrees == 51)
        let duplicate: ZKeen.Fleet = try decode(["self": origin, "peers": [origin], "realm": "test"])
        precondition((try? duplicate.verified(for: panel)) == nil)
        let stamp = String(repeating: "b", count: 64)
        let folder: ZKeen.Folder = try decode(["volumes": [["id": stamp, "name": "USB", "base": "allowed"]],
            "entries": [["name": "file.txt", "stamp": stamp, "size": 20, "dir": false]],
            "path": "allowed", "free": 100, "offset": 0, "next": 0, "truncated": false, "setup": false])
        let listing = try folder.checked(stamp, "", 0)
        precondition(listing.entries.count == 1)
        let bin: ZKeen.Trash = try decode(["entries": [
            ["stamp": stamp, "partial": true, "size": 1],
            ["stamp": stamp, "name": "file.txt", "size": 1, "dir": false, "id": sid]
        ]])
        precondition(bin.entries.count == 1 && bin.entries.first?.name == "file.txt")
        precondition((try? folder.checked(stamp, "", 128)) == nil)
        precondition((try? folder.checked(stamp, "other", 0)) == nil)
        precondition((try? folder.checked(sid, "", 0)) == nil)
        for part in ["", ".", "..", ".env", "auth.json", "server.KEY", "a\\b", "a/b", " item", "a\u{000d}", "a\u{202e}b", String(repeating: "x", count: 256)] {
            precondition((try? ZKeen.join("dir", part)) == nil)
        }
        precondition(!ZKeen.safePath("../a") && !ZKeen.safePath("a//b"))
        let key = try ZKeen.join("folder", "смета 1+.xlsx")
        precondition(key == "folder/смета 1+.xlsx")
        print("Panel origin, actions and USB contracts passed")
    }
}
