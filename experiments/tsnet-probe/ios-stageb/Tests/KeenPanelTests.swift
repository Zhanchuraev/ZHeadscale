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
        try checkNetwork(panel, key: stamp)
        try checkResume(panel, key: stamp)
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

    static func checkNetwork(_ endpoint: ZRouterEndpoint, key: String) throws {
        let url = try ZKeen.target(endpoint, "monitor/history", query: ["period": "hour"])
        precondition(url.path == "/api/monitor/history" && url.query == "period=hour")
        let points: [[String: Any]] = [
            ["at": 60, "resources": ["CPU": 2450, "Temp": 522, "RAM": 3000], "rx": 1024, "tx": 0],
            ["at": 120, "resources": ["CPU": -1, "Temp": -1000], "rx": NSNull()],
            ["at": 240, "resources": ["CPU": 0, "Temp": -35], "rx": 2048]]
        let raw: ZKeen.History = try decode(["period": "hour", "server_time": 291, "step": 60, "points": points])
        let history = try raw.checked("hour")
        precondition((try? raw.checked("week")) == nil)
        precondition(history.samples(.cpu).map(\.value) == [24.5, 0])
        precondition(history.samples(.temp).map(\.value) == [52.2, -3.5])
        precondition(history.samples(.rx).map(\.value) == [1,2])
        precondition(history.samples(.ram).map(\.value) == [30])
        precondition(history.samples(.tx).map(\.value) == [0])
        precondition(history.samples(.temp).map(\.segment) == [0,1])

        let group: [String: Any] = ["name": "Office", "sources": ["a","b"], "lists": ["a": ["list"]], "dns": true]
        let origin: ZKeen.Control = try decode(["source": "router", "revision": key,
            "network": ["access": ["policies": [group], "members": ["Office": ["pc"]]],
                        "settings": ["accept_routes": true, "accept_dns": false]]])
        let access = origin.network.access!
        let rule = access.policies[0]
        let clients = [ZKeen.LANDevice(id: "pc", mode: "all", grouped: true),
                       ZKeen.LANDevice(id: "blocked", mode: "deny", grouped: false)]
        precondition(access.editable(rule, devices: clients) == ["pc"])
        precondition(rule.narrowed(["a"], dns: true)?["sources"] as? [String] == ["a"])
        precondition(rule.narrowed(["b"], dns: true) == nil && rule.narrowed(["unlisted"], dns: false) == nil)
        precondition(rule.narrowed(["a", "b"], dns: true) == nil)
        let copied = rule.copy(from: origin, to: "other", chosen: ["pc"], devices: clients, access: access)!
        precondition(copied.count == 4 && copied["from"] as? String == "router" && copied["revision"] as? String == key)
        precondition(rule.copy(from: origin, to: "router", chosen: ["pc"], devices: clients, access: access) == nil)
        precondition(rule.copy(from: origin, to: "other", chosen: ["blocked"], devices: clients, access: access) == nil)
        let pending: [String: Any] = ["owner": true, "failed": false, "id": String(key.prefix(32)), "action": "policy", "seconds": 119]
        let op: ZKeen.Operation = try decode(["id": String(key.prefix(24)), "state": "done",
                                             "result": ["ok": true, "pending": pending]])
        let trial: ZKeen.Trial = try decode(pending)
        precondition(trial.matches(op.trial) && !trial.matches(nil))
        var other = pending
        other["id"] = String(repeating: "a", count: 32)
        let foreign: ZKeen.Trial = try decode(other)
        precondition(!foreign.matches(op.trial))

        let fresh: ZKeen.Catalog = try decode(["revision": key, "enabled": false, "pending": false,
                                             "drift": false, "entries": [], "catalog": NSNull()])
        let row: [String: Any] = ["name":"Office","kind":"list","entries":["one.test","2001:db8::1"],
                                  "enabled":true, "policy":"system","compact":true]
        let rawCatalog = try JSONSerialization.data(withJSONObject: ["catalog": [row]])
        try ZKeen.Catalog.validateFields(rawCatalog)
        var unknown = row
        unknown["new_policy_option"] = true
        let newer = try JSONSerialization.data(withJSONObject: ["catalog": [unknown]])
        precondition((try? ZKeen.Catalog.validateFields(newer)) == nil)
        let saved: ZKeen.CatalogRow = try decode(row)
        let params = try fresh.params([saved])
        precondition(params["entries"] as? [String] == ["one.test"])
        precondition(params["enabled"] as? Bool == true)
        precondition((try? fresh.params([saved,saved])) == nil)
        let changes: [[String: Any]] = [
            ["name":"Раздавать маршруты", "before":false, "after":true],
            ["name":"Список адресов и доменов", "before":[], "after":["one.test"]],
            ["name":"Объявляемые подсети", "before":[], "after":["1.1.1.1/32"]],
            ["name":"Записи и списки", "before":[], "after":["Office"]]]
        let input: [String: Any] = ["id":String(key.prefix(32)), "action":"public_routes", "message":"Test",
                                     "catalog":[row], "changes":changes]
        let proposal: ZKeen.Plan = try decode(input)
        _ = try ZKeen.Catalog.review(proposal, wanted: [saved])
        var altered = saved
        altered.name = "Other"
        precondition((try? ZKeen.Catalog.review(proposal, wanted: [altered])) == nil)
        var unsafe = input
        var bad = changes
        bad[2]["after"] = ["0.0.0.0/0"]
        unsafe["changes"] = bad
        let rejected: ZKeen.Plan = try decode(unsafe)
        precondition((try? ZKeen.Catalog.review(rejected, wanted: [saved])) == nil)
    }

    static func checkResume(_ endpoint: ZRouterEndpoint, key: String) throws {
        let disk = ZKeen.Disk(id: key, name: "USB", base: "docs")
        func location(_ realm: String) throws -> ZFolderSync.Location {
            try ZFolderSync.Location(endpoint, account: "test", realm: realm, disk: disk, path: "docs",
                                     folder: FileManager.default.temporaryDirectory, nested: true)
        }
        let here = try location("first")
        let other = try location("second")
        let file = ZFolderSync.Local(name: "a.txt", size: 2, modified: Date(timeIntervalSince1970: 42))
        let get = ZKeen.Entry(name: "b.txt", stamp: key, dir: false, size: 2, modified: nil, partial: nil, id: nil)
        let batch = ZFolderSync.Batch(here, send: [file], receive: [get])
        var journal = ZFolderSync.Journal()
        try journal.update(batch, replacing: nil)
        let saved = try PropertyListEncoder().encode(journal)
        var restored = try PropertyListDecoder().decode(ZFolderSync.Journal.self, from: saved)
        precondition(restored.batch(at: other) == nil)
        var pending = restored.batch(at: here)!
        let plan = try ZFolderSync.Plan.compare([file], [get])
        precondition(pending.remaining(plan) == ["a.txt","b.txt"])
        let replaced = ZFolderSync.Local(name: "a.txt", size: 2, modified: Date(timeIntervalSince1970: 43))
        let changed = ZKeen.Entry(name: "b.txt", stamp: String(repeating: "a", count: 64),
                                  dir: false, size: 2, modified: nil, partial: nil, id: nil)
        let stale = try ZFolderSync.Plan.compare([replaced], [changed])
        precondition(pending.remaining(stale).isEmpty)
        let alreadyCopied = try ZFolderSync.Plan.compare([file], [get, get.named("a.txt")])
        precondition(pending.remaining(alreadyCopied) == ["b.txt"])
        pending.complete("a.txt")
        try restored.update(pending, replacing: batch)
        precondition(restored.batch(at: here)?.remaining(plan) == ["b.txt"])
        precondition((try? restored.update(batch, replacing: batch)) == nil)
        let last = pending
        pending.complete("b.txt")
        try restored.update(pending, replacing: last)
        precondition(restored.batches.isEmpty)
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
