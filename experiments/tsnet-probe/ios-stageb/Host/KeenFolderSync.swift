import Foundation

// Only missing names can be copied. Equal sizes are not proof that the
// contents match. Even case or Unicode-normalization collisions reserve a name.
enum ZFolderSync {
    static let maxItems = 512
    static let maxFolders = 96
    static let maxDepth = 8

    static func split(_ name: String) throws -> (folder: String, leaf: String) {
        let parts = name.components(separatedBy: "/")
        guard !name.isEmpty, ZKeen.safePath(name), parts.count <= maxDepth + 1,
              let leaf = parts.last else { throw ZKeenError.changed }
        return (parts.dropLast().joined(separator: "/"), leaf)
    }
    static func joined(_ directory: String, _ path: String) throws -> String {
        var result = directory
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            result = try ZKeen.join(result, String(component))
        }
        return result
    }
    static let maxSize: Int64 = 2_147_483_648
    struct Local: Codable, Equatable {
        let name: String
        let size: Int64
        let modified: Date?
        var directory = false
        var transferable: Bool {
            !directory && (try? ZFolderSync.split(name)) != nil && (0...maxSize).contains(size) && modified != nil
        }
    }
    struct Pair {
        let local: Local
        let remote: ZKeen.Entry

        // Compare a stamped download in bounded blocks. Never install it or
        // open the local file for writing. Reject stale, short or changed files.
        func identical(in root: URL, download: URL) throws -> Bool {
            let url = try ZFolderSync.target(root, relative: local.name, create: false)
            func validate() throws {
                guard local.transferable, remote.name == local.name, remote.size == local.size,
                      unchangedPath(url, under: root, relative: local.name),
                      try localItem(url, relative: local.name) == local,
                      try localItem(download).size == local.size else { throw ZKeenError.changed }
            }
            try validate()
            let left = try FileHandle(forReadingFrom: url)
            defer { try? left.close() }
            let right = try FileHandle(forReadingFrom: download)
            defer { try? right.close() }
            var remaining = Int(local.size)
            var same = true
            while remaining > 0 {
                try Task.checkCancellation()
                let n = min(remaining, 256 * 1024)
                guard let a = try left.read(upToCount: n), a.count == n,
                      let b = try right.read(upToCount: n), b.count == n else { throw ZKeenError.changed }
                if a != b { same = false; break }
                remaining -= n
            }
            try validate()
            return same
        }
    }

    struct Plan {
        let send: [Local]
        let receive: [ZKeen.Entry]
        var conflicts: [String]
        var pending: [Pair]
        let excluded: Int
        var identical = 0
        var pendingBytes: Int64 { pending.reduce(0) { $0 + $1.local.size } }

        mutating func record(_ pair: Pair, identical match: Bool) {
            guard let i = pending.firstIndex(where: { $0.local == pair.local && $0.remote.stamp == pair.remote.stamp }) else { return }
            pending.remove(at: i)
            if match { identical += 1 }
            else { conflicts.append(pair.local.name) }
        }

        static func compare(_ local: [Local], _ remote: [ZKeen.Entry]) throws -> Plan {
            guard local.count <= maxItems, remote.count <= maxItems else { throw ZKeenError.oversized }
            let left = Dictionary(grouping: local) { $0.name.lowercased() }
            let right = Dictionary(grouping: remote) { $0.name.lowercased() }
            var send: [Local] = []
            var receive: [ZKeen.Entry] = []
            var conflicts: [String] = []
            var excluded = 0
            var pairs = [Pair]()
            // A parent is traversable only after its spelling and type were
            // checked. A conflicting directory blocks its whole subtree.
            var folders: Set<String> = [""]
            for key in Set(left.keys).union(right.keys).sorted() {
                let phone = left[key] ?? []
                let usb = right[key] ?? []
                if phone.count > 1 || usb.count > 1 {
                    conflicts.append(key)
                    continue
                }
                let a = phone.first
                let b = usb.first
                guard let name = a?.name ?? b?.name, let split = try? ZFolderSync.split(name),
                      folders.contains(split.folder) else { excluded += 1; continue }
                if a?.directory == true || b?.dir == true {
                    if (a == nil || a?.directory == true) && (b == nil || b?.dir == true) &&
                        b?.partial != true && (a == nil || b == nil || a?.name == b?.name) {
                        folders.insert(name)
                    } else { conflicts.append(name) }
                    continue
                }
                let canSend = a?.transferable == true
                let canReceive = b.map { !$0.dir && $0.partial != true &&
                    ZKeen.hex($0.stamp,64) && (0...maxSize).contains($0.size) } ?? false
                if let a, let b {
                    if canSend && canReceive && a.name.utf8.elementsEqual(b.name.utf8) && a.size == b.size {
                        pairs.append(Pair(local: a, remote: b))
                    }
                    else { conflicts.append(b.name) }
                } else if let a, canSend {
                    send.append(a)
                } else if let b, canReceive {
                    receive.append(b)
                } else { excluded += 1 }
            }
            return Plan(send: send, receive: receive, conflicts: conflicts, pending: pairs, excluded: excluded)
        }
    }

    static func unchangedPath(_ url: URL, under root: URL, relative: String) -> Bool {
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let expected = relative.isEmpty ? base : base.appendingPathComponent(relative)
        return url.resolvingSymlinksInPath().standardizedFileURL.path == expected.standardizedFileURL.path
    }

    static func localItem(_ url: URL, relative: String? = nil) throws -> Local {
        let fresh = URL(fileURLWithPath: url.path)
        let attrs = try fresh.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey,
                                                      .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let regular = attrs.isRegularFile == true && attrs.isSymbolicLink == false
        let directory = attrs.isDirectory == true && attrs.isSymbolicLink == false && attrs.isPackage != true
        return Local(name: relative ?? url.lastPathComponent, size: regular ? Int64(attrs.fileSize ?? -1) : -1,
                     modified: regular ? attrs.contentModificationDate : nil, directory: directory)
    }

    static func scan(_ folder: URL, nested: Bool = false) throws -> [Local] {
        var items: [Local] = []
        var queue: [(URL,String)] = [(folder, "")]
        var count = 0
        while let (current, prefix) = queue.popLast() {
            count += 1
            guard count <= maxFolders else { throw ZKeenError.oversized }
            guard current.isFileURL, unchangedPath(current, under: folder, relative: prefix),
                  try localItem(current).directory else { throw ZKeenError.changed }
            let children = try FileManager.default.contentsOfDirectory(at: current, includingPropertiesForKeys: nil,
                                                                       options: [.skipsHiddenFiles])
            guard items.count + children.count <= maxItems else { throw ZKeenError.oversized }
            for child in children {
                let name = child.lastPathComponent
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                let row = try localItem(child, relative: relative)
                items.append(row)
                guard nested, row.directory, ZKeen.validName(name) else { continue }
                guard relative.split(separator: "/").count <= maxDepth else { throw ZKeenError.oversized }
                queue.append((child,relative))
            }
        }
        return items
    }

    // Only descend into real directories, checking every component again
    // immediately before transfer. Never follow a symlink or a file package.
    static func target(_ root: URL, relative: String, create: Bool) throws -> URL {
        let parts = try split(relative)
        var directory = root
        guard root.isFileURL, try localItem(root).directory else { throw ZKeenError.changed }
        var prefix = ""
        for component in parts.folder.split(separator: "/") {
            prefix = try ZKeen.join(prefix, String(component))
            directory = directory.appendingPathComponent(String(component), isDirectory: true)
            if create && !FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            }
            guard unchangedPath(directory, under: root, relative: prefix), try localItem(directory).directory
            else { throw ZKeenError.changed }
        }
        return directory.appendingPathComponent(parts.leaf, isDirectory: false)
    }

    static func install(_ file: URL, entry: ZKeen.Entry, in folder: URL) throws {
        let name = try split(entry.name)
        guard file.lastPathComponent == name.leaf, !entry.dir else { throw ZKeenError.invalid }
        let target = try ZFolderSync.target(folder, relative: entry.name, create: true)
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
    @State private var nested = false
    @State private var plan: ZFolderSync.Plan?
    @State private var selected = Set<String>()
    @State private var prompt = false
    @State private var copying = false
    @State private var stopped = false
    @State private var progress = ""
    @State private var saved: ZFolderSync.Batch?
    @State private var discard = false

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            Section {
                Text(disk.name + " /" + path)
                Toggle("Включая вложенные папки", isOn: $nested)
                    .disabled(manager.busy)
                    .onChange(of: nested) { _, _ in
                        selected = []
                        saved = nil
                        plan = nil
                        progress = ""
                    }
                Button("Выбрать папку в «Файлах»") { picking = true }.disabled(manager.busy)
                if let directory {
                    Button("Сравнить снова · " + directory.lastPathComponent) { compare(directory) }.disabled(manager.busy)
                }
                if !progress.isEmpty { Text(progress).font(.footnote) }
                if copying {
                    Button("Остановить после файла") { stopped = true }.disabled(stopped)
                }
            } header: { Text("Синхронизация с USB") }
            footer: { Text("Копируются только недостающие файлы. На каждой стороне до 512 объектов, 96 папок и 8 уровней вложенности. До 2 ГиБ на файл. Нужные папки создаются при копировании. Без удаления и замены. iOS может ненадолго продолжить копирование в фоне. Для возобновления после перезапуска войдите в ту же панель и повторно выберите обе папки с тем же режимом вложенности.") }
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
        .confirmationDialog("Забыть очередь для этой пары папок?", isPresented: $discard, titleVisibility: .visible) {
            Button("Забыть очередь без удаления файлов", role: .destructive) {
                guard let previous = saved else { return }
                manager.run {
                    var empty = previous
                    empty.send.removeAll()
                    empty.receive.removeAll()
                    try ZFolderSync.Journal.save(empty, replacing: previous)
                    saved = nil
                    selected = []
                }
            }
            Button("Отмена", role: .cancel) {}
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
        if let saved {
            let available = saved.remaining(plan)
            Section("Сохранённая очередь · \(saved.count)") {
                Text("Готово к продолжению · \(available.count). Перенесённые, изменённые или недоступные файлы повторно не отправляются.")
                ForEach(saved.names, id: \.self) { name in
                    Label(name, systemImage: available.contains(name) ? "arrow.right.circle" : "exclamationmark.triangle")
                        .font(.footnote)
                }
                Button("Забыть очередь", role: .destructive) { discard = true }.disabled(manager.busy)
            }
        }
        Section("Сравнение") {
            LabeledContent("Содержимое совпало", value: String(plan.identical))
            if !plan.pending.isEmpty {
                DisclosureGroup("Не проверено · \(plan.pending.count)") {
                    ForEach(plan.pending, id: \.local.name) { pair in Text(verbatim: pair.local.name) }
                }
                let volume = ByteCountFormatter.string(fromByteCount: plan.pendingBytes, countStyle: .file)
                Button("Сверить содержимое · загрузить до " + volume) { verify(plan) }
                    .disabled(manager.busy)
                Text("Для сверки одноимённых файлов одинакового размера приложение по очереди скачает временные копии с USB. Непроверенные файлы останутся на месте.").font(.footnote)
            }
            LabeledContent("Исключено", value: String(plan.excluded))
            if !plan.conflicts.isEmpty {
                DisclosureGroup("Конфликты · \(plan.conflicts.count)") {
                    ForEach(plan.conflicts, id: \.self) { name in Text(verbatim: name) }
                }
            }
            Text("При конфликте переименуйте нужную копию и сравните снова.").font(.footnote)
            Button((saved == nil ? "Копировать выбранные · " : "Продолжить очередь · ") + String(selected.count)) { prompt = true }
                .disabled(selected.isEmpty || manager.busy)
        }
        if saved == nil && !plan.send.isEmpty {
            Section("Из «Файлов» на USB · \(plan.send.count)") {
                Button("Выбрать все для отправки") { selected.formUnion(plan.send.map(\.name)) }
                ForEach(plan.send, id: \.name) { row in choice(row.name, row.size) }
            }
        }
        if saved == nil && !plan.receive.isEmpty {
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

    private func list(_ current: String) async throws -> ([ZKeen.Entry], UInt64?) {
        var entries: [ZKeen.Entry] = []
        var offset = 0
        var directoryStamp: String?
        while offset < ZFolderSync.maxItems {
            let input: [String: Any] = ["action": "list", "volume": disk.id, "path": current, "offset": offset]
            let reply: ZKeen.Folder = try await manager.api.read("usb-manager", input)
            let page = try reply.checked(disk.id, current, offset)
            guard !page.setup, page.path == current, page.volumes?.first(where: { $0.id == disk.id })?.base == disk.base else {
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

    private func remote(_ recursive: Bool) async throws -> ([ZKeen.Entry], UInt64?) {
        var queue = [""]
        var result: [ZKeen.Entry] = []
        var free: UInt64?
        var count = 0
        while let prefix = queue.popLast() {
            if stopped { throw CancellationError() }
            count += 1
            guard count <= ZFolderSync.maxFolders else { throw ZKeenError.oversized }
            let current = prefix.isEmpty ? path : try ZFolderSync.joined(path, prefix)
            let (items, available) = try await list(current)
            if prefix.isEmpty { free = available }
            guard items.count + result.count <= ZFolderSync.maxItems else { throw ZKeenError.oversized }
            for item in items {
                let relative = try ZKeen.join(prefix, item.name)
                result.append(item.named(relative))
                if recursive && item.dir && item.partial != true {
                    guard relative.split(separator: "/").count <= ZFolderSync.maxDepth else { throw ZKeenError.oversized }
                    queue.append(relative)
                }
            }
        }
        return (result, free)
    }

    private func uploadParent(_ folder: String, known: Set<String>) async throws -> (String, Set<String>) {
        var present = known
        var parent = path
        var relative = ""
        for part in folder.split(separator: "/") {
            let name = String(part)
            relative = try ZKeen.join(relative, name)
            let next = try ZKeen.join(parent, name)
            if !present.contains(relative) {
                let input: [String: Any] = ["action": "mkdir", "volume": disk.id, "path": parent, "name": name]
                let created: ZKeen.Acknowledgement = try await manager.api.read("usb-manager", input)
                guard created.ok else { throw ZKeenError.pending }
                present.insert(relative)
            }
            parent = next
        }
        return (parent, present)
    }

    private func location(_ folder: URL, nested: Bool) throws -> ZFolderSync.Location {
        guard let fleet = manager.fleet else { throw ZKeenError.expired }
        return try ZFolderSync.Location(manager.api.endpoint, account: manager.account, realm: fleet.realm,
                                        disk: disk, path: path, folder: folder, nested: nested)
    }

    private func compare(_ folder: URL) {
        let recursive = nested
        stopped = false
        manager.run {
            plan = nil
            progress = ""
            selected = []
            saved = nil
            directory = folder
            guard folder.startAccessingSecurityScopedResource() else { throw ZKeenError.forbidden }
            defer { folder.stopAccessingSecurityScopedResource() }
            let local = try await Task.detached { try ZFolderSync.scan(folder, nested: recursive) }.value
            let (usb, _) = try await remote(recursive)
            let fresh = try ZFolderSync.Plan.compare(local, usb)
            let scope = try location(folder, nested: recursive)
            saved = try ZFolderSync.Journal.read().batch(at: scope)
            selected = saved?.remaining(fresh) ?? []
            plan = fresh
        }
    }

    private func verify(_ snapshot: ZFolderSync.Plan) {
        guard let folder = directory, !snapshot.pending.isEmpty else { return }
        manager.run {
            guard folder.startAccessingSecurityScopedResource() else { throw ZKeenError.forbidden }
            defer { folder.stopAccessingSecurityScopedResource() }
            var checked = snapshot
            copying = true
            stopped = false
            defer {
                copying = false
                plan = checked
                progress = "Проверено · \(snapshot.pending.count - checked.pending.count) из \(snapshot.pending.count)"
            }
            for (index, pair) in snapshot.pending.enumerated() {
                if stopped || Task.isCancelled { break }
                progress = "Сверка \(index + 1) из \(snapshot.pending.count) · " + pair.local.name
                do {
                    let relative = try ZFolderSync.split(pair.remote.name)
                    let parent = relative.folder.isEmpty ? path : try ZFolderSync.joined(path, relative.folder)
                    let file = try await manager.api.download(pair.remote.named(relative.leaf), volume: disk.id, folder: parent)
                    let temporary = ZExportedFile(file)
                    defer { withExtendedLifetime(temporary) {} }
                    let match = try await Task.detached { try pair.identical(in: folder, download: file) }.value
                    checked.record(pair, identical: match)
                } catch {
                    // A read failure is neither a match nor permission to replace.
                    manager.errorText = "Сверка прервана. Обновите список файлов и проверьте доступ к обеим папкам."
                    break
                }
            }
        }
    }

    private func start() {
        guard let snapshot = plan, let folder = directory, !selected.isEmpty else { return }
        let outbound = snapshot.send.filter { selected.contains($0.name) }
        let inbound = snapshot.receive.filter { selected.contains($0.name) }
        let recursive = nested
        let total = outbound.count + inbound.count
        let previous = saved
        let requested = selected
        guard total > 0 else { return }
        manager.run {
            let window = manager.beginTransfer()
            defer { window.finish() }
            try await manager.verifySelection()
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
            let local = try await Task.detached { try ZFolderSync.scan(folder, nested: recursive) }.value
            let (usb, free) = try await remote(recursive)
            let verified = try ZFolderSync.Plan.compare(local, usb)
            guard outbound.allSatisfy({ verified.send.contains($0) }),
                  inbound.allSatisfy({ item in verified.receive.contains { $0.name == item.name && $0.stamp == item.stamp && $0.size == item.size } })
            else { throw ZKeenError.changed }
            if let free, outbound.reduce(UInt64(0), { $0 + UInt64($1.size) }) > free { throw ZKeenError.server("usb_full") }
            let scope = try location(folder, nested: recursive)
            var batch = previous ?? ZFolderSync.Batch(scope, send: outbound, receive: inbound)
            guard batch.location == scope, batch.remaining(verified) == requested else { throw ZKeenError.changed }
            try Task.checkCancellation()
            try ZFolderSync.Journal.save(batch, replacing: previous)
            saved = batch
            var known = Set(usb.filter(\.dir).map(\.name))
            for item in outbound {
                try Task.checkCancellation()
                if stopped { break }
                progress = "\(done + 1) из \(total) · на USB · " + item.name
                let relative = try ZFolderSync.split(item.name)
                let (parent, folders) = try await uploadParent(relative.folder, known: known)
                known = folders
                let file = try ZFolderSync.target(folder, relative: item.name, create: false)
                guard ZFolderSync.unchangedPath(file, under: folder, relative: item.name),
                      try ZFolderSync.localItem(file, relative: item.name) == item else { throw ZKeenError.changed }
                try await manager.api.upload(file, volume: disk.id, folder: parent, space: free)
                guard ZFolderSync.unchangedPath(file, under: folder, relative: item.name),
                      try ZFolderSync.localItem(file, relative: item.name) == item else { throw ZKeenError.changed }
                let before = batch
                batch.complete(item.name)
                try ZFolderSync.Journal.save(batch, replacing: before)
                saved = batch.count > 0 ? batch : nil
                done += 1
            }
            for item in inbound {
                try Task.checkCancellation()
                if stopped { break }
                progress = "\(done + 1) из \(total) · с USB · " + item.name
                let relative = try ZFolderSync.split(item.name)
                let parent = relative.folder.isEmpty ? path : try ZFolderSync.joined(path, relative.folder)
                let file = try await manager.api.download(item.named(relative.leaf), volume: disk.id, folder: parent)
                let temporary = ZExportedFile(file)
                defer { withExtendedLifetime(temporary) {} }
                try Task.checkCancellation()
                try await Task.detached { try ZFolderSync.install(file, entry: item, in: folder) }.value
                let before = batch
                batch.complete(item.name)
                try ZFolderSync.Journal.save(batch, replacing: before)
                saved = batch.count > 0 ? batch : nil
                done += 1
            }
            success = done == total
            try await refresh()
        }
    }
}
#endif
