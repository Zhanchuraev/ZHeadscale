import Foundation

// Only missing names can be copied. Equal sizes are not proof that the
// contents match. Even case or Unicode-normalization collisions reserve a name.
enum ZFolderSync {
    static let maxItems = 512
    static let maxSize: Int64 = 2_147_483_648
    struct Local: Equatable {
        let name: String
        let size: Int64
        let modified: Date?
        var transferable: Bool { ZKeen.validName(name) && (0...maxSize).contains(size) && modified != nil }
    }
    struct Plan {
        let send: [Local]
        let receive: [ZKeen.Entry]
        let conflicts: [String]
        let sameSize: Int
        let excluded: Int

        static func compare(_ local: [Local], _ remote: [ZKeen.Entry]) throws -> Plan {
            guard local.count <= maxItems, remote.count <= maxItems else { throw ZKeenError.oversized }
            let left = Dictionary(grouping: local) { $0.name.lowercased() }
            let right = Dictionary(grouping: remote) { $0.name.lowercased() }
            var send: [Local] = []
            var receive: [ZKeen.Entry] = []
            var conflicts: [String] = []
            var excluded = 0
            var same = 0
            for key in Set(left.keys).union(right.keys).sorted() {
                let phone = left[key] ?? []
                let usb = right[key] ?? []
                if phone.count > 1 || usb.count > 1 {
                    conflicts.append(key)
                    continue
                }
                let a = phone.first
                let b = usb.first
                let canSend = a?.transferable == true
                let canReceive = b.map { !$0.dir && $0.partial != true && ZKeen.validName($0.name) &&
                    ZKeen.hex($0.stamp,64) && (0...maxSize).contains($0.size) } ?? false
                if let a, let b {
                    if canSend && canReceive && a.name == b.name && a.size == b.size { same += 1 }
                    else { conflicts.append(b.name) }
                } else if let a, canSend {
                    send.append(a)
                } else if let b, canReceive {
                    receive.append(b)
                } else { excluded += 1 }
            }
            return Plan(send: send, receive: receive, conflicts: conflicts, sameSize: same, excluded: excluded)
        }
    }

    static func localItem(_ url: URL) throws -> Local {
        let fresh = URL(fileURLWithPath: url.path)
        let attrs = try fresh.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let regular = attrs.isRegularFile == true && attrs.isSymbolicLink == false
        return Local(name: url.lastPathComponent, size: regular ? Int64(attrs.fileSize ?? -1) : -1,
                     modified: regular ? attrs.contentModificationDate : nil)
    }

    static func scan(_ folder: URL) throws -> [Local] {
        let attrs = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folder.isFileURL, attrs.isDirectory == true, attrs.isSymbolicLink == false else { throw ZKeenError.changed }
        let items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        guard items.count <= maxItems else { throw ZKeenError.oversized }
        return try items.map(localItem)
    }

    static func install(_ file: URL, entry: ZKeen.Entry, in folder: URL) throws {
        guard file.lastPathComponent == entry.name, ZKeen.validName(entry.name) else { throw ZKeenError.invalid }
        let target = folder.appendingPathComponent(entry.name, isDirectory: false)
        // moveItem refuses an existing destination, including a file created
        // while the stamped download was in flight.
        try FileManager.default.moveItem(at: file, to: target)
        guard try localItem(target).size == entry.size else { throw ZKeenError.changed }
    }
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

struct ZKeenFolderSync: View {
    @ObservedObject var manager: ZKeenManager
    let disk: ZKeen.Disk
    let path: String
    let refresh: @MainActor () async throws -> Void
    @State private var directory: URL?
    @State private var picking = false
    @State private var plan: ZFolderSync.Plan?
    @State private var selected = Set<String>()
    @State private var prompt = false
    @State private var copying = false
    @State private var stopped = false
    @State private var progress = ""

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            Section {
                Text(disk.name + " /" + path)
                Button("Выбрать папку в «Файлах»") { picking = true }.disabled(manager.busy)
                if let directory {
                    Button("Сравнить снова · " + directory.lastPathComponent) { compare(directory) }.disabled(manager.busy)
                }
                if !progress.isEmpty { Text(progress).font(.footnote) }
                if copying {
                    Button("Остановить после файла") { stopped = true }.disabled(stopped)
                }
            } header: { Text("Синхронизация с USB") }
            footer: { Text("Только недостающие файлы верхнего уровня. До 512 объектов в каждой папке, до 2 ГиБ на файл. Без удаления и замены. Оставьте экран открытым до завершения.") }
            if let plan {
                queue(plan)
            }
        }
        .navigationTitle("Сравнить папки").navigationBarTitleDisplayMode(.inline)
        .onDisappear { stopped = true }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            if let url = try? result.get() { compare(url) }
            else { manager.errorText = "Нет доступа к папке. Выберите другую папку в «Файлах»." }
        }
        .alert("Скопировать выбранные файлы?", isPresented: $prompt) {
            Button("Копировать") { start() }
            Button("Отмена", role: .cancel) {}
        } message: { Text(verbatim: confirmation) }
    }

    private var confirmation: String {
        guard let plan, let directory else { return "" }
        let uploads = plan.send.filter { selected.contains($0.name) }.count
        let downloads = plan.receive.filter { selected.contains($0.name) }.count
        return "\(disk.name) /\(path) · на USB \(uploads)\n«Файлы» / \(directory.lastPathComponent) · с USB \(downloads)"
    }

    @ViewBuilder private func queue(_ plan: ZFolderSync.Plan) -> some View {
        Section("Сравнение") {
            LabeledContent("Совпали имя и размер", value: String(plan.sameSize))
            LabeledContent("Исключено", value: String(plan.excluded))
            if !plan.conflicts.isEmpty {
                DisclosureGroup("Конфликты · \(plan.conflicts.count)") {
                    ForEach(plan.conflicts, id: \.self) { name in Text(verbatim: name) }
                }
            }
            Text("Содержимое одноимённых файлов не сверяется. При конфликте переименуйте нужную копию и сравните снова.").font(.footnote)
            Button("Копировать выбранные · \(selected.count)") { prompt = true }
                .disabled(selected.isEmpty || manager.busy)
        }
        if !plan.send.isEmpty {
            Section("Из «Файлов» на USB · \(plan.send.count)") {
                Button("Выбрать все для отправки") { selected.formUnion(plan.send.map(\.name)) }
                ForEach(plan.send, id: \.name) { row in choice(row.name, row.size) }
            }
        }
        if !plan.receive.isEmpty {
            Section("С USB в «Файлы» · \(plan.receive.count)") {
                Button("Выбрать все для получения") { selected.formUnion(plan.receive.map(\.name)) }
                ForEach(plan.receive, id: \.stamp) { row in choice(row.name, row.size) }
            }
        }
    }
    private func choice(_ name: String, _ size: Int64) -> some View {
        Toggle(isOn: Binding(get: { selected.contains(name) }, set: { enabled in
            if enabled { selected.insert(name) } else { selected.remove(name) }
        })) {
            Text(verbatim: name)
            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption)
        }
    }

    private func remote() async throws -> ([ZKeen.Entry], UInt64?) {
        var entries: [ZKeen.Entry] = []
        var offset = 0
        var directoryStamp: String?
        while offset < ZFolderSync.maxItems {
            let input: [String: Any] = ["action": "list", "volume": disk.id, "path": path, "offset": offset]
            let reply: ZKeen.Folder = try await manager.api.read("usb-manager", input)
            let page = try reply.checked(disk.id, path, offset)
            guard !page.setup, page.path == path, page.volumes?.first(where: { $0.id == disk.id })?.base == disk.base else {
                throw ZKeenError.changed
            }
            if offset == 0 { directoryStamp = page.directory_stamp }
            guard page.directory_stamp == directoryStamp else { throw ZKeenError.changed }
            entries.append(contentsOf: page.entries)
            if !page.truncated {
                guard Set(entries.map(\.stamp)).count == entries.count else { throw ZKeenError.changed }
                return (entries, page.free)
            }
            offset = page.next
        }
        throw ZKeenError.oversized
    }

    private func compare(_ folder: URL) {
        manager.run {
            plan = nil
            progress = ""
            selected = []
            directory = folder
            guard folder.startAccessingSecurityScopedResource() else { throw ZKeenError.forbidden }
            defer { folder.stopAccessingSecurityScopedResource() }
            let local = try await Task.detached { try ZFolderSync.scan(folder) }.value
            let (usb, _) = try await remote()
            plan = try ZFolderSync.Plan.compare(local, usb)
        }
    }

    private func start() {
        guard let snapshot = plan, let folder = directory, !selected.isEmpty else { return }
        let outbound = snapshot.send.filter { selected.contains($0.name) }
        let inbound = snapshot.receive.filter { selected.contains($0.name) }
        let total = outbound.count + inbound.count
        manager.run {
            copying = true
            stopped = false
            selected = []
            plan = nil
            var done = 0
            var success = false
            defer {
                copying = false
                progress = (success ? "Завершено" : "Остановлено") + " · \(done) из \(total). Сравните папки перед повтором."
            }
            guard folder.startAccessingSecurityScopedResource() else { throw ZKeenError.forbidden }
            defer { folder.stopAccessingSecurityScopedResource() }
            let local = try await Task.detached { try ZFolderSync.scan(folder) }.value
            let (usb, free) = try await remote()
            let verified = try ZFolderSync.Plan.compare(local, usb)
            guard outbound.allSatisfy({ verified.send.contains($0) }),
                  inbound.allSatisfy({ item in verified.receive.contains { $0.name == item.name && $0.stamp == item.stamp && $0.size == item.size } })
            else { throw ZKeenError.changed }
            if let free, outbound.reduce(UInt64(0), { $0 + UInt64($1.size) }) > free { throw ZKeenError.server("usb_full") }
            for item in outbound {
                if stopped { break }
                progress = "\(done + 1) из \(total) · на USB · " + item.name
                let file = folder.appendingPathComponent(item.name, isDirectory: false)
                guard try ZFolderSync.localItem(file) == item else { throw ZKeenError.changed }
                try await manager.api.upload(file, volume: disk.id, folder: path, space: free)
                guard try ZFolderSync.localItem(file) == item else { throw ZKeenError.changed }
                done += 1
            }
            for item in inbound {
                if stopped { break }
                progress = "\(done + 1) из \(total) · с USB · " + item.name
                let file = try await manager.api.download(item, volume: disk.id, folder: path)
                let temporary = ZExportedFile(file)
                defer { withExtendedLifetime(temporary) {} }
                try await Task.detached { try ZFolderSync.install(file, entry: item, in: folder) }.value
                done += 1
            }
            success = done == total
            try await refresh()
        }
    }
}
#endif
