import Foundation

// A saved name never becomes a path or a write request. On resume we intersect
// the checkpoint with a brand-new no-overwrite plan in the same security scope.
extension ZFolderSync {
    struct Location: Codable, Equatable {
        let server, owner, realm, account, router, address: String
        let port: Int
        let disk, base, remote, local: String
        let nested: Bool

        init(_ panel: ZRouterEndpoint, account: String, realm: String, disk: ZKeen.Disk, path: String,
             folder: URL, nested: Bool) throws {
            guard !account.isEmpty, !realm.isEmpty, folder.isFileURL, ZKeen.safePath(path),
                  ZKeen.hex(disk.id, 64) else { throw ZKeenError.changed }
            self.server = panel.server
            owner = panel.owner
            self.realm = realm
            self.account = account
            router = panel.id
            address = panel.ip
            port = panel.port
            self.disk = disk.id
            base = disk.base
            remote = path
            local = folder.standardizedFileURL.path
            self.nested = nested
        }
    }

    struct Batch: Codable, Equatable {
        struct Download: Codable, Equatable {
            let name, stamp: String
            let size: Int64
            init(_ item: ZKeen.Entry) { name = item.name; stamp = item.stamp; size = item.size }
        }
        let location: Location
        var send: [Local]
        var receive: [Download]
        var count: Int { send.count + receive.count }
        var names: [String] { send.map(\.name) + receive.map(\.name) }

        init(_ location: Location, send: [Local], receive: [ZKeen.Entry]) {
            self.location = location
            self.send = send
            self.receive = receive.map(Download.init)
        }
        func remaining(_ plan: Plan) -> Set<String> {
            let outbound = plan.send.filter { send.contains($0) }.map(\.name)
            let inbound = plan.receive.filter { receive.contains(Download($0)) }.map(\.name)
            return Set(outbound + inbound)
        }
        mutating func complete(_ name: String) {
            send.removeAll { $0.name == name }
            receive.removeAll { $0.name == name }
        }
    }

    struct Journal: Codable {
        private(set) var batches: [Batch] = []
        func batch(at location: Location) -> Batch? { batches.first { $0.location == location } }
        mutating func update(_ next: Batch, replacing previous: Batch?) throws {
            guard batch(at: next.location) == previous, next.count <= 2 * maxItems,
                  Set(next.names).count == next.count else { throw ZKeenError.changed }
            batches.removeAll { $0.location == next.location }
            if next.count > 0 { batches.append(next) }
        }

        #if os(iOS)
        private static func file() throws -> URL {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
            var directory = root.appendingPathComponent("USB-Transfers", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            return directory.appendingPathComponent("queue-v1.plist")
        }
        static func read() throws -> Self {
            let file = try file()
            guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
            let bytes = try Data(contentsOf: file)
            guard bytes.count <= 8 * 1024 * 1024 else { throw ZKeenError.oversized }
            return try PropertyListDecoder().decode(Self.self, from: bytes)
        }
        @MainActor static func save(_ batch: Batch, replacing old: Batch?) throws {
            var journal = try read()
            try journal.update(batch, replacing: old)
            let data = try PropertyListEncoder().encode(journal)
            guard data.count <= 8 * 1024 * 1024 else { throw ZKeenError.oversized }
            try data.write(to: file(), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        #endif
    }
}
