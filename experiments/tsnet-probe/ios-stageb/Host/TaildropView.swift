#if os(iOS)
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

// UIDocumentPicker imports a local copy, including for files in iCloud Drive
// and third-party providers. Keep this object alive across confirmation and
// transfer. Never remove a provider's original or its parent directory.
final class ZImportedDocument: @unchecked Sendable {
    let url: URL
    let byteCount: Int64?
    private let scoped: Bool
    private let temporaryCopy: Bool

    init(url: URL) throws {
        guard url.isFileURL, !url.lastPathComponent.isEmpty else {
            throw H2TProfileUIError("«Файлы» не вернули документ. Выберите файл заново.")
        }
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
        byteCount = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        temporaryCopy = path.hasPrefix(tmp.hasSuffix("/") ? tmp : tmp + "/")
    }

    deinit {
        if temporaryCopy,
           let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           values.isRegularFile == true, values.isSymbolicLink != true {
            try? FileManager.default.removeItem(at: url)
        }
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    func open() throws -> FileHandle {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey])
        guard values.isDirectory != true, values.isSymbolicLink != true, values.isRegularFile != false else {
            throw H2TProfileUIError("Выберите отдельный файл. Папку можно отправить в ZIP-архиве.")
        }
        return try FileHandle(forReadingFrom: url)
    }


}

private struct ZDocumentPicker: UIViewControllerRepresentable {
    typealias Selection = Result<ZImportedDocument, Error>
    let finish: (Selection?) -> Void

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var finish: ((Selection?) -> Void)?
        init(_ finish: @escaping (Selection?) -> Void) { self.finish = finish }

        private func complete(_ selection: Selection?) {
            let handler = finish
            finish = nil
            handler?(selection)
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { complete(nil); return }
            complete(Result { try ZImportedDocument(url: url) })
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { complete(nil) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // File providers may assign a generic type to an arbitrary attachment.
        // Their contents are checked by the respective parsers after import.
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .content], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    static func dismantleUIViewController(_ picker: UIDocumentPickerViewController, coordinator: Coordinator) {
        picker.delegate = nil
        coordinator.finish = nil
    }
}

private struct ZDocumentImportModifier: ViewModifier {
    @Binding var isPresented: Bool
    let completion: (Result<ZImportedDocument, Error>) -> Void
    @State private var pending: Result<ZImportedDocument, Error>?

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented, onDismiss: {
            // Wait for UIKit to finish dismissing before changing the form.
            // A swipe or Cancel produces no result and preserves prior input.
            let result = pending
            pending = nil
            if let result { completion(result) }
        }) {
            ZDocumentPicker { result in
                pending = result
                isPresented = false
            }
        }
    }
}

extension View {
    func zDocumentImporter(isPresented: Binding<Bool>,
                           completion: @escaping (Result<ZImportedDocument, Error>) -> Void) -> some View {
        modifier(ZDocumentImportModifier(isPresented: isPresented, completion: completion))
    }
}

private struct DropNetwork: Equatable {
    let server: String
    let ip: String
}

private struct DropTarget: Identifiable, Decodable, Equatable {
    let id, name, ip: String
    var title: String { name.isEmpty || name == ip ? ip : "\(name) · \(ip)" }
}

private struct DropFile: Identifiable, Decodable, Equatable {
    let name: String
    let size: Int64
    var id: Data { Data(name.utf8) }

    func validate() throws {
        let forbidden = CharacterSet.controlCharacters.union(
            CharacterSet(charactersIn: "/\\:\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}"))
        guard size >= 0, !name.isEmpty, name.utf8.count <= 255,
              name != ".", name != "..", name.rangeOfCharacter(from: forbidden) == nil else {
            throw H2TProfileUIError("Не удалось использовать это имя файла. Переименуйте файл и повторите отправку.")
        }
    }
}

private struct DropReply: Decodable {
    let ok: Bool
    let targets: [DropTarget]?
    let files: [DropFile]?
    let state, error, data: String?
    let offset, size: Int64?
    let eof: Bool?
}

private struct DropProgress: Equatable {
    let label: String
    let bytes, total: Int64
}

// Hold the private, temporary copy only while the system export sheet needs it.
// The inbox original stays intact even if the user cancels the save dialog.
private final class DropExport: Identifiable {
    let id = UUID()
    let url: URL

    init(file: DropFile) throws {
        try file.validate()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        url = directory.appendingPathComponent(file.name, isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
                                              attributes: [.protectionKey: FileProtectionType.complete]) else {
            try? FileManager.default.removeItem(at: directory)
            throw H2TProfileUIError("Не удалось создать копию. Проверьте свободное место на устройстве.")
        }
    }

    deinit { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

// File I/O and JSON/base64 conversion run outside the main actor. No local
// filesystem path crosses the sandbox boundary, only one bounded chunk at a time.
private struct DropClient {
    let vpn: H2TVPNController
    let network: DropNetwork
    private static let chunkSize = 48 * 1024
    private var invalidReply: H2TProfileUIError {
        H2TProfileUIError("VPN вернул неполные данные. Проверьте соединение и повторите попытку.")
    }

    func request(_ action: String, _ fields: [String: String] = [:]) async throws -> DropReply {
        try Task.checkCancellation()
        var payload = fields
        payload["action"] = "taildrop-" + action
        let bytes = try await vpn.taildropMessage(payload, server: network.server, ip: network.ip)
        guard let reply = try? JSONDecoder().decode(DropReply.self, from: bytes) else { throw invalidReply }
        guard reply.ok, reply.state != "error" else {
            throw H2TProfileUIError(reply.error.flatMap { $0.isEmpty ? nil : $0 } ?? "Передача файлов недоступна.")
        }
        return reply
    }

    private func close(_ id: String) async {
        _ = try? await vpn.taildropMessage(["action": "taildrop-cancel", "id": id],
                                           server: network.server, ip: network.ip)
    }

    typealias Report = @MainActor (DropProgress) -> Void

    func send(document: ZImportedDocument, target: DropTarget, report: Report) async throws {
        defer { withExtendedLifetime(document) {} }
        let input = try document.open()
        defer { try? input.close() }
        guard let size = Int64(exactly: try input.seekToEnd()) else {
            throw H2TProfileUIError("Не удалось определить размер файла.")
        }
        try input.seek(toOffset: 0)
        let file = DropFile(name: document.url.lastPathComponent, size: size)
        try file.validate()
        let id = UUID().uuidString
        do {
            let begin = try await request("begin", ["id": id, "name": file.name, "size": String(file.size),
                                                     "target": target.id])
            guard begin.state == "staging", begin.offset == 0 else { throw invalidReply }
            var offset: Int64 = 0
            let changed = H2TProfileUIError("Файл изменился во время чтения. Выберите его заново.")
            while offset < file.size {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: Self.chunkSize), !chunk.isEmpty,
                      Int64(chunk.count) <= file.size - offset else { throw changed }
                let reply = try await request("upload", ["id": id, "offset": String(offset),
                                                         "data": chunk.base64EncodedString()])
                offset += Int64(chunk.count)
                guard reply.state == "staging", reply.offset == offset else { throw invalidReply }
                await report(DropProgress(label: "Подготовка файла", bytes: offset, total: file.size))
            }
            if let extra = try input.read(upToCount: 1), !extra.isEmpty { throw changed }
            var reply = try await request("send", ["id": id])
            while reply.state == "sending" {
                guard let count = reply.offset, (0...file.size).contains(count) else { throw invalidReply }
                // The last byte read by the provider does not mean delivery.
                let phase = count == file.size ? "Жду подтверждения от \(target.title)" : "Отправка на \(target.title)"
                await report(DropProgress(label: phase, bytes: count, total: file.size))
                try await Task.sleep(nanoseconds: 400_000_000)
                reply = try await request("progress", ["id": id])
            }
            guard reply.state == "done", reply.offset == file.size else { throw invalidReply }
        } catch {
            await close(id)
            throw error
        }
        await close(id)
    }

    func receive(_ file: DropFile, report: Report) async throws -> DropExport {
        let export = try DropExport(file: file)
        let output = try FileHandle(forWritingTo: export.url)
        let id = UUID().uuidString
        var offset: Int64 = 0
        do {
            repeat {
                let reply = try await request("read", ["id": id, "name": file.name, "offset": String(offset)])
                guard reply.size == file.size, let encoded = reply.data, encoded.utf8.count <= 65536,
                      let chunk = Data(base64Encoded: encoded), chunk.count <= Self.chunkSize,
                      Int64(chunk.count) <= file.size - offset, let next = reply.offset,
                      next == offset + Int64(chunk.count), reply.eof == (next == file.size),
                      !chunk.isEmpty || next == file.size else { throw invalidReply }
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
                offset = next
                await report(DropProgress(label: "Подготовка к сохранению", bytes: offset, total: file.size))
            } while offset < file.size
            try output.close()
        } catch {
            try? output.close()
            await close(id)
            throw error
        }
        return export
    }
}

@MainActor
private final class DropStore: ObservableObject {
    @Published var recipientID: String
    @Published private(set) var targets = [DropTarget]()
    @Published private(set) var files = [DropFile]()
    @Published private(set) var loading = false
    @Published private(set) var loaded = false
    @Published private(set) var progress: DropProgress?
    @Published private(set) var cancelling = false
    @Published private(set) var deleting = false
    @Published var export: DropExport?
    @Published private(set) var outgoing: ZImportedDocument?
    @Published var error = ""
    @Published var notice = ""
    @Published private(set) var listError = ""
    @Published private(set) var failedRecipient: DropTarget?
    private var client: DropClient?
    private var operation: Task<Void, Never>?
    private var revision = UUID()
    private let clock = ContinuousClock()
    private var lastUpdate: ContinuousClock.Instant?

    init(recipientID: String) { self.recipientID = recipientID }

    var busy: Bool { progress != nil || deleting }
    var recipient: DropTarget? { targets.first { $0.id == recipientID } }

    func use(_ next: DropClient?) {
        guard client?.network != next?.network else { return }
        operation?.cancel()
        operation = nil
        revision = UUID()
        if let previous = client?.network, previous != next?.network { recipientID = "" }
        client = next
        export = nil
        outgoing = nil
        targets = []
        files = []
        loading = false
        loaded = false
        progress = nil
        cancelling = false
        deleting = false
        error = ""
        notice = ""
        listError = ""
        failedRecipient = nil
    }

    func refresh() async {
        guard let client, !busy, !loading, export == nil else { return }
        let token = revision
        loading = true
        defer { if token == revision { loading = false } }
        do {
            let reply = try await client.request("list")
            guard token == revision, !Task.isCancelled else { return }
            let recipients = (reply.targets ?? []).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            let incoming = (reply.files ?? []).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            if targets != recipients { targets = recipients }
            if files != incoming { files = incoming }
            if !listError.isEmpty { listError = "" }
            loaded = true
        } catch is CancellationError {
        } catch {
            guard token == revision, !Task.isCancelled else { return }
            targets = []
            files = []
            loaded = false
            // A successful background refresh must never erase a failed send.
            listError = error.localizedDescription
        }
    }

    func cancel() {
        guard progress != nil else { return }
        cancelling = true
        operation?.cancel()
    }

    func select(_ document: ZImportedDocument?) {
        guard !busy else { return }
        outgoing = document
        notice = ""
        error = ""
        failedRecipient = nil
    }

    func send(to target: DropTarget, network: DropNetwork) {
        guard network == client?.network, recipient == target, let outgoing else {
            error = "Получатель изменился. Выберите устройство заново."
            return
        }
        start("Подготовка файла", sendingTo: target) { client, report in
            try await client.send(document: outgoing, target: target, report: report)
            return .sent(target)
        }
    }

    func save(_ file: DropFile, network: DropNetwork?) {
        guard let network, network == client?.network, files.contains(file) else {
            error = "Обновите список входящих и выберите файл заново."
            return
        }
        start("Подготовка к сохранению") { client, report in
            .ready(try await client.receive(file, report: report))
        }
    }

    func delete(_ file: DropFile, network: DropNetwork) {
        guard client?.network == network, files.contains(where: { $0.id == file.id && $0.size == file.size }) else {
            error = "Список входящих изменился. Обновите его и выберите файл заново."
            return
        }
        start(nil) { client, _ in
            _ = try await client.request("delete", ["name": file.name, "size": String(file.size)])
            return .deleted(file)
        }
    }

    private enum Outcome { case sent(DropTarget), ready(DropExport), deleted(DropFile) }

    private func start(_ label: String?, sendingTo target: DropTarget? = nil,
                       action: @escaping (DropClient, DropClient.Report) async throws -> Outcome) {
        guard let client, !busy, export == nil else { return }
        let token = UUID()
        revision = token
        loading = false
        error = ""
        notice = ""
        failedRecipient = nil
        lastUpdate = nil
        cancelling = false
        deleting = label == nil
        progress = label.map { DropProgress(label: $0, bytes: 0, total: 0) }
        operation = Task { @MainActor [weak self] in
            defer {
                if let self, token == self.revision {
                    self.progress = nil
                    self.deleting = false
                    self.cancelling = false
                    self.operation = nil
                }
            }
            do {
                let result = try await action(client) { [weak self] update in
                    guard let self, token == self.revision, !Task.isCancelled, self.progress != update else { return }
                    let now = self.clock.now
                    if let last = self.lastUpdate, update.label == self.progress?.label,
                       update.bytes != update.total, last.duration(to: now) < .milliseconds(100) { return }
                    self.lastUpdate = now
                    self.progress = update
                }
                guard let self, token == self.revision else { return }
                switch result {
                case .sent(let target):
                    self.outgoing = nil
                    self.notice = "Файл отправлен на \(target.title)."
                case .ready(let file): if !Task.isCancelled { self.export = file }
                case .deleted(let file):
                    self.files.removeAll { $0.id == file.id }
                    self.notice = "Файл удалён из входящих."
                }
            } catch {
                guard let self, token == self.revision else { return }
                if label != nil && (Task.isCancelled || error is CancellationError) {
                    self.notice = target == nil
                        ? "Сохранение отменено. Файл остался во входящих."
                        : "Передача остановлена. Перед повтором проверьте входящие на устройстве получателя."
                } else {
                    self.failedRecipient = target
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

private struct DropSavePicker: UIViewControllerRepresentable {
    let export: DropExport
    let finish: (Bool) -> Void

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: (Bool) -> Void
        init(_ finish: @escaping (Bool) -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(!urls.isEmpty)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(false) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [export.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

@MainActor
struct ZTaildropView: View {
    @ObservedObject var vpn: H2TVPNController
    @StateObject private var store: DropStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var picking = false
    @State private var selectedNetwork: DropNetwork?
    @State private var confirmDelete = false
    @State private var pendingDelete: DropFile?

    let inboxOnly: Bool
    init(vpn: H2TVPNController, recipientID: String = "", inboxOnly: Bool = false) {
        self.inboxOnly = inboxOnly
        self.vpn = vpn
        _store = StateObject(wrappedValue: DropStore(recipientID: recipientID))
    }

    private var network: DropNetwork? {
        guard vpn.running, !vpn.providerUnavailable, !vpn.retryingConnection,
              let server = vpn.configuredServerAddress, !server.isEmpty, !vpn.connectedIP.isEmpty else { return nil }
        return DropNetwork(server: server, ip: vpn.connectedIP)
    }

    var body: some View {
        List {
            if network == nil {
                ContentUnavailableView("Нет связи с VPN", systemImage: "network.slash",
                    description: Text("Подключитесь к Headscale, чтобы пользоваться Taildrop."))
            } else {
                transferStatus
                if !store.listError.isEmpty {
                    Section {
                        Label(store.listError, systemImage: "exclamationmark.triangle")
                        Button("Обновить список") { Task { await store.refresh() } }.disabled(store.loading)
                    }
                }
                if store.loaded {
                    if !inboxOnly { sending }
                    inbox
                } else if store.loading {
                    ProgressView("Проверяю устройства и входящие…")
                }
            }
        }
        .navigationTitle(inboxOnly ? "Входящие файлы" : "Передача файлов")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { Task { await store.refresh() } } label: {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
                .disabled(network == nil || store.busy || store.loading)
                .accessibilityLabel("Обновить устройства и входящие")
            }
        }
        .refreshable { await store.refresh() }
        .task(id: network) {
            store.use(network.map { DropClient(vpn: vpn, network: $0) })
            guard network != nil else { return }
            if !picking { await store.refresh() }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 12_000_000_000) } catch { return }
                if scenePhase == .active && !picking && !confirmDelete { await store.refresh() }
            }
        }
        .onChange(of: network) { _, _ in
            confirmDelete = false
            pendingDelete = nil
            selectedNetwork = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !picking { Task { await store.refresh() } }
        }
        .onChange(of: store.notice) { _, message in announce(message) }
        .onChange(of: store.error) { _, message in announce(message) }
        .onChange(of: store.listError) { _, message in announce(message) }
        .onDisappear { store.cancel() }
        .zDocumentImporter(isPresented: $picking) { result in
            guard selectedNetwork == network, network != nil else {
                store.error = "Сеть изменилась. Выберите файл заново."
                return
            }
            switch result {
            case .success(let document):
                store.select(document)
            case .failure(let error):
                // Never let a failed replacement send the previously selected file.
                store.select(nil)
                store.error = error.localizedDescription
            }
        }
        .alert("Удалить файл из входящих?", isPresented: $confirmDelete) {
            Button("Удалить", role: .destructive) {
                if let file = pendingDelete, let selectedNetwork { store.delete(file, network: selectedNetwork) }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("«\(pendingDelete?.name ?? "")» исчезнет из Taildrop. Копии в приложении «Файлы» останутся.")
        }
        .sheet(item: $store.export) { file in
            DropSavePicker(export: file) { saved in
                guard store.export?.id == file.id else { return }
                store.export = nil
                if saved { store.notice = "Копия сохранена. Оригинал остался во входящих." }
            }
        }
    }

    private func announce(_ message: String) {
        guard scenePhase == .active, !message.isEmpty, UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    @ViewBuilder private var transferStatus: some View {
        if let value = store.progress {
            Section {
                let phase = store.cancelling ? "Останавливаю передачу…" : value.label
                VStack(alignment: .leading, spacing: 8) {
                    Text(phase).font(.headline)
                    if value.total > 0 {
                        ProgressView(value: Double(value.bytes), total: Double(value.total))
                        Text("\(format(value.bytes)) из \(format(value.total))")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    } else { ProgressView() }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(phase))
                .accessibilityValue(Text(value.total > 0 ? "\(format(value.bytes)) из \(format(value.total))" : ""))
                Button("Отменить передачу", role: .cancel) { store.cancel() }.disabled(store.cancelling)
            } footer: {
                Text("До завершения передачи оставьте ZHeadscale открытым.")
            }
        } else if store.deleting {
            ProgressView("Удаляю файл…")
        } else if !store.error.isEmpty {
            Section {
                Label(store.error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.primary, .orange)
            }
        } else if !store.notice.isEmpty {
            Label(store.notice, systemImage: "info.circle").font(.subheadline)
        }
    }

    private var sending: some View {
        Section {
            Button {
                selectedNetwork = network
                picking = true
            } label: {
                HStack(spacing: 12) {
                    ZTile("folder.fill").accessibilityHidden(true)
                    Text(store.outgoing == nil ? "Выбрать файл" : "Выбрать другой файл")
                }
                .frame(minHeight: 44)
            }
            if let file = store.outgoing {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(file.url.lastPathComponent).font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        if let size = file.byteCount {
                            Text(format(size)).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    .privacySensitive()
                    .accessibilityElement(children: .combine)
                    Spacer()
                    Button { store.select(nil) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Убрать файл из отправки")
                }
            }
            if store.targets.isEmpty {
                Label("Нет доступных получателей", systemImage: "person.2.slash")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Получатель", selection: $store.recipientID) {
                    Text("Выбрать устройство").tag("")
                    if !store.recipientID.isEmpty && store.recipient == nil {
                        Text("Недоступно").tag(store.recipientID)
                    }
                    ForEach(store.targets) { target in Text(target.title).tag(target.id) }
                }
                .pickerStyle(.navigationLink)
                if let file = store.outgoing, let target = store.recipient, let network {
                    let retry = store.failedRecipient == target
                    Button {
                        store.send(to: target, network: network)
                    } label: {
                        Label(retry ? "Отправить ещё раз" : "Отправить файл",
                              systemImage: retry ? "arrow.clockwise" : "paperplane.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityValue(Text("\(file.url.lastPathComponent), получатель \(target.title)"))
                }
            }
        } header: {
            Text("Отправить")
        } footer: {
            if store.targets.isEmpty {
                Text("Откройте Tailscale на другом устройстве своей учётной записи и обновите список. Устройства с тегами не принимают файлы через Taildrop.")
            } else if store.outgoing != nil && store.recipientID.isEmpty {
                Text("Теперь выберите получателя и нажмите «Отправить».")
            } else if !store.recipientID.isEmpty && store.recipient == nil {
                Text("Выбранное устройство сейчас не принимает файлы. Проверьте подключение и поддержку Taildrop.")
            } else if let target = store.failedRecipient, store.recipient == target {
                Text("Перед повтором проверьте входящие на устройстве получателя, чтобы не отправить копию.")
            } else {
                Text("Здесь показаны только устройства, которым ваша сеть разрешает получать файлы через Taildrop.")
            }
        }
        .disabled(store.busy)
    }

    private var inbox: some View {
        Section {
            if store.files.isEmpty {
                ContentUnavailableView("Пока пусто", systemImage: "tray",
                    description: Text("Здесь появятся файлы, отправленные на это устройство через Taildrop."))
            }
            ForEach(store.files) { file in
                Button { store.save(file, network: network) } label: {
                    HStack(spacing: 12) {
                        ZTile("doc.fill", color: H2TStyle.indigo).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.name).lineLimit(2).truncationMode(.middle).foregroundStyle(.primary)
                            Text(format(file.size)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "square.and.arrow.down")
                    }
                    .padding(.vertical, 4)
                    .frame(minHeight: 44)
                    .privacySensitive()
                }
                .accessibilityLabel(Text(file.name))
                .accessibilityValue(Text(format(file.size)))
                .accessibilityHint("Открывает выбор папки для сохранения копии в приложении «Файлы».")
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) {
                        pendingDelete = file
                        selectedNetwork = network
                        confirmDelete = true
                    } label: { Label("Удалить", systemImage: "trash") }
                    .disabled(store.busy)
                }
            }
        } header: {
            HStack {
                Text(inboxOnly ? "Taildrop" : "Входящие")
                Spacer()
                Text(store.files.count.formatted()).monospacedDigit()
            }
        } footer: {
            if !store.files.isEmpty {
                Text("Нажмите на файл, чтобы сохранить копию. Для удаления из входящих смахните строку влево.")
            }
        }
        .disabled(store.busy)
    }

    private func format(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}
#endif
