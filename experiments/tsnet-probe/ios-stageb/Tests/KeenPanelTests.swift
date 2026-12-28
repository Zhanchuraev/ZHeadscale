import Foundation
import NetworkExtension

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
        let plan: ZKeen.Plan = try decode(["id": sid, "action": "fleet-control", "message": "Test",
            "changes": [["name": "DNS", "before": true, "after": false]]])
        let preview = try plan.checked("fleet-control")
        precondition((try? plan.checked("settings")) == nil)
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
        let endpoint = try ZKeen.target(panel, "route-sync")
        precondition(endpoint.host == panel.ip && endpoint.path == "/api/route-sync")
        try checkSubscriptions(stamp)
        try checkSync(stamp)
        checkDiagnosis()
        print("Panel, guarded controls, Geo feeds, USB sync and disconnect diagnostics passed")
    }

    static func checkSubscriptions(_ key: String) throws {
        for version in ["6.9.9", "7", "dev", "7.0.0-beta", "7.0.", "70.x.y"] {
            precondition(!ZKeen.supportsLocalTrial(version))
        }
        precondition(ZKeen.supportsLocalTrial("v7.0.0") && ZKeen.supportsLocalTrial("10.2.0"))
        func feed(_ address: String, _ group: String = "youtube", _ hours: Int = 6) -> ZGeo.Spec {
            .init(name: "Example", address: address, mode: "geosite", code: group, period: hours)
        }
        let url = "https://example.test/geosite.dat"
        let one = feed(url)
        precondition(one.valid && one.group == "YOUTUBE" && one.hours == 6)
        for bad in ["http://example.test/a","https://u@example.test/a","https://example.test/a?token","https://example.test/#q","file:///tmp/x"] {
            precondition(!feed(bad).valid)
        }
        precondition(!feed(url,"bad group").valid && !feed(url,"ok",3).valid)
        let merged = ZGeo.Spec(name: "Example", address: url, mode: "geosite", code: "youtube", period: 6,
                              more: "geoip DE https://example.test/geoip.dat\nhttps://example.test/a.txt", exclusions: "example.com")
        let restored: ZGeo.Spec = try decode(merged.body)
        precondition(restored == merged && restored.valid && restored.extra?.count == 2 && restored.exclude == ["example.com"])
        precondition(!ZGeo.Source("unknown DE https://example.test/data").valid)
        precondition(!ZGeo.Source("https://example.test/?private").valid)
        let lists: [[String: Any]] = [["name": "Example", "entries": ["example.test"]]]
        let preview: ZGeo.Preview = try decode(["receipt": key, "lists": lists])
        precondition((try? preview.checked(one)) != nil)
        let invalid: ZGeo.Preview = try decode(["receipt": "x", "lists": lists])
        precondition((try? invalid.checked(one)) == nil)
        let data: [String: Any] = ["lists": lists, "spec": one.body, "changed": 100]
        let state: ZGeo.State = try decode(["drafts": [key: data], "realm": "net", "revision": key])
        precondition((try? state.checked(for: "other")) == nil)
        let checked = try state.checked(for: "net")
        precondition(checked.ids == [key] && checked.matches(feed(url, "youtube", 24)) != nil)
        precondition(checked.confirmed(["op": "save", "spec": one.body]))
        precondition(!checked.confirmed(["op": "save", "spec": merged.body]))
        precondition(!checked.confirmed(["op": "pause", "id": key]))
        precondition(!checked.confirmed(["op": "follow", "id": key]))
        precondition(!checked.confirmed(["op": "delete", "id": key]))
        let draft = checked.drafts[key]!
        precondition(draft.canFollow(on: "7.0.0") && !draft.canFollow(on: "6.0.0"))
        var failed = data
        failed["failed"] = true
        let retry: ZGeo.Draft = try decode(failed)
        precondition(!retry.canFollow(on: "7.0.0"))
    }

    static func checkSync(_ stamp: String) throws {
        func local(_ name: String, _ size: Int64 = 4) -> ZFolderSync.Local {
            .init(name: name, size: size, modified: Date(timeIntervalSince1970: 123))
        }
        func usb(_ name: String, _ size: Int64 = 4) -> ZKeen.Entry {
            .init(name: name, stamp: stamp, dir: false, size: size, modified: nil, partial: nil, id: nil)
        }
        let left = [local("new.txt"), local("both.txt"), local("d.txt"), local("case.txt"),
                    local("blocked.key"), local("large.jpg", ZFolderSync.maxSize+1)]
        let right = [usb("both.txt"), usb("d.txt", 5), usb("CASE.txt"), usb("receive.txt")]
        let plan = try ZFolderSync.Plan.compare(left, right)
        precondition(plan.send.map(\.name) == ["new.txt"] && plan.receive.map(\.name) == ["receive.txt"])
        precondition(plan.pending.count == 1 && plan.identical == 0 && plan.pendingBytes == 4 && plan.conflicts.count == 2 && plan.excluded == 2)
        let overflow = Array(repeating: local("a"), count: ZFolderSync.maxItems+1)
        precondition((try? ZFolderSync.Plan.compare(overflow, [])) == nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("source")
        let dest = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: false)
        let file = source.appendingPathComponent("test.txt")
        try Data([1,2,3,4]).write(to: file)
        try ZFolderSync.install(file, entry: usb("test.txt"), in: dest)
        try Data([0,0,0,0]).write(to: file)
        precondition((try? ZFolderSync.install(file, entry: usb("test.txt"), in: dest)) == nil)
        let bytes = try Data(contentsOf: dest.appendingPathComponent("test.txt"))
        let scanned = try ZFolderSync.scan(dest)
        precondition(bytes == Data([1,2,3,4]) && scanned.first?.transferable == true)
        // Same name and length alone may never label a file identical.
        var mismatch = try ZFolderSync.Plan.compare(scanned, [usb("test.txt")])
        let pair = mismatch.pending[0]
        let same = try pair.identical(in: dest, download: file)
        precondition(!same)
        mismatch.record(pair, identical: same)
        precondition(mismatch.pending.isEmpty && mismatch.identical == 0 && mismatch.conflicts == ["test.txt"])
        precondition(mismatch.send.isEmpty && mismatch.receive.isEmpty)
        let untouched = try Data(contentsOf: dest.appendingPathComponent("test.txt"))
        precondition(untouched == bytes)
        try bytes.write(to: file)
        var equal = try ZFolderSync.Plan.compare(scanned, [usb("test.txt")])
        let exact = try pair.identical(in: dest, download: file)
        equal.record(pair, identical: exact)
        precondition(equal.identical == 1 && equal.pending.isEmpty && equal.conflicts.isEmpty)
        try Data([0]).write(to: file)
        precondition((try? pair.identical(in: dest, download: file)) == nil)
        try bytes.write(to: file)
        let child = "receipts/2026/test.txt"
        try ZFolderSync.install(file, entry: usb(child), in: dest)
        // Installation consumes the temporary file. Simulate a fresh stamped
        // download when comparing the next snapshot, as the app does.
        precondition(!FileManager.default.fileExists(atPath: file.path))
        try bytes.write(to: file)
        let shallow = try ZFolderSync.scan(dest)
        let nested = try ZFolderSync.scan(dest, nested: true)
        precondition(!shallow.contains { $0.name == child } && nested.contains { $0.name == child })
        let nestedFile = dest.appendingPathComponent(child)
        let nestedPair = ZFolderSync.Pair(local: try ZFolderSync.localItem(nestedFile, relative: child), remote: usb(child))
        precondition((try? nestedPair.identical(in: dest, download: file)) == true)
        try Data().write(to: nestedFile)
        precondition((try? nestedPair.identical(in: dest, download: file)) == nil)
        try bytes.write(to: nestedFile)
        let missing = try ZFolderSync.Plan.compare(nested, [])
        precondition(missing.send.map(\.name).contains(child))
        let collision = try ZFolderSync.Plan.compare(nested, [usb("receipts")])
        precondition(!collision.send.map(\.name).contains(child) && collision.conflicts == ["receipts"])
        let folder = ZKeen.Entry(name: "docs", stamp: stamp, dir: true, size: 0, modified: nil, partial: nil, id: nil)
        let remoteTree = try ZFolderSync.Plan.compare([], [folder, usb("docs/a.txt"), usb("missing/b.txt")])
        precondition(remoteTree.receive.map(\.name) == ["docs/a.txt"])
        for bad in ["../bad.txt", "/etc/passwd", "a//b", "docs/.hidden/a", "a/b/c/d/e/f/g/h/i/j"] {
            precondition((try? ZFolderSync.target(dest, relative: bad, create: true)) == nil)
        }
        let link = dest.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        precondition((try? ZFolderSync.target(dest, relative: "link/secret.txt", create: true)) == nil)
    }

    static func checkDiagnosis() {
        let now = Date(timeIntervalSince1970: 123456)
        func diagnosis(_ reason: NEProviderStopReason, age: Double = 0) -> ZDisconnectDiagnosis? {
            let item = ZTunnelStop(date: now.addingTimeInterval(-age), reason: reason.rawValue, warning: false)
            return ZDisconnectDiagnosis.diagnose(item, observed: false, startup: false, warning: false,
                                                 extensionMissing: false, invalid: false, errorCode: nil, now: now)
        }
        let code = NEVPNConnectionError.serverAddressResolutionFailed.rawValue
        let dns = ZDisconnectDiagnosis.diagnose(nil, observed: true, startup: false, warning: false,
                                                  extensionMissing: false, invalid: false, errorCode: code,
                                                  connectionError: true, now: now)
        let unrelated = ZDisconnectDiagnosis.diagnose(nil, observed: true, startup: false, warning: false,
                                                        extensionMissing: false, invalid: false, errorCode: code, now: now)
        precondition(dns?.title.hasPrefix("DNS") == true && dns?.title != unrelated?.title)
        let recent = ZTunnelStop(date: now, reason: 0, warning: true, exitUnavailable: true, incidents: 2,
                                 lastSuccess: now.addingTimeInterval(-43))
        precondition(recent.context.contains("43") && recent.context.contains("2"))
        precondition(diagnosis(.userInitiated) == nil)
        precondition(diagnosis(.noNetworkAvailable)?.title == "Нет подключения к сети")
        precondition(diagnosis(.providerFailed)?.title == "Сбой расширения VPN")
        precondition(diagnosis(.providerFailed, age: 86400) == nil && diagnosis(.providerFailed, age: -1) == nil)
    }
}
