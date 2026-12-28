#if os(iOS)
import SwiftUI
import UIKit

final class ZExportedFile: Identifiable {
    let url: URL
    // Created exclusively by ZKeenClient.download in a unique temporary folder.
    init(_ url: URL) { self.url = url }
    deinit {
        let folder = url.deletingLastPathComponent()
        guard UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}

private struct ZExportPicker: UIViewControllerRepresentable {
    let file: ZExportedFile
    let finish: () -> Void
    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: () -> Void
        init(_ finish: @escaping () -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish() }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [file.url], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
}

struct ZKeenUSB: View {
    @ObservedObject var manager: ZKeenManager
    @State private var disk = ""
    @State private var directory: ZKeen.Folder?
    @State private var trash: [ZKeen.Entry]?
    @State private var pick = false
    @State private var export: ZExportedFile?
    @State private var prompt = false
    @State private var name = ""
    private enum FileAction: String {
        case upload = "Загрузить"
        case prepare = "Подготовить накопитель"
        case mkdir = "Создать папку"
        case restore = "Восстановить"
        case rename = "Переименовать"
        case trash = "В корзину"
    }
    @State private var action = FileAction.mkdir
    @State private var selected: ZKeen.Entry?
    @State private var document: ZImportedDocument?

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            if let folder = directory {
                if let volume = folder.volumes?.first(where: { $0.id == disk }) {
                    controls(volume, folder)
                    contents(folder)
                } else {
                    Section("Накопители") {
                        if (folder.volumes ?? []).isEmpty { Text("Доступных накопителей нет") }
                        ForEach(folder.volumes ?? []) { device in
                            Button { open(device.id, "") } label: { Label(device.name, systemImage: "externaldrive") }
                        }
                    }
                }
            }
            Button("Обновить") { open(disk, directory?.path ?? "", directory?.offset ?? 0) }
        }
        .navigationTitle("Файлы USB").navigationBarTitleDisplayMode(.inline)
        .onAppear { if directory == nil { open("", "") } }
        .zDocumentImporter(isPresented: $pick) { result in
            do {
                let item = try result.get()
                document = item
                ask(.upload, nil, item.url.lastPathComponent)
            } catch { manager.errorText = "Не удалось открыть выбранный файл." }
        }
        .sheet(item: $export) { file in ZExportPicker(file: file) { export = nil } }
        .alert(action.rawValue, isPresented: $prompt) {
            promptControls
        } message: { Text(verbatim: promptMessage) }
    }

    private var promptMessage: String {
        let path: String = directory?.path ?? ""
        let item: String = selected?.name ?? name
        return "/\(path)\n\(item)"
    }

    @ViewBuilder private var promptControls: some View {
        if action == .mkdir || action == .rename {
            TextField("Имя", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
        }
        Button(action.rawValue) { apply() }
        Button("Отмена", role: .cancel) { document = nil }
    }

    private func controls(_ volume: ZKeen.Disk, _ folder: ZKeen.Folder) -> some View {
        Section {
            Button("Все накопители") { open("", "") }
            if folder.path != volume.base {
                Button("На уровень выше") { open(disk, folder.path.components(separatedBy: "/").dropLast().joined(separator: "/")) }
            }
            if folder.setup {
                Button("Создать папку на накопителе") { ask(.prepare) }
            } else {
                if let free = folder.free {
                    LabeledContent("Свободно", value: size(Int64(clamping: free)))
                }
                if trash == nil {
                    NavigationLink {
                        ZKeenFolderSync(manager: manager, disk: volume, path: folder.path) {
                            try await load(volume.id, folder.path, 0)
                        }
                    } label: { Label("Сравнить и синхронизировать", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(manager.busy)
                }
                Button("Загрузить файл") { pick = true }
                Button("Создать папку") { ask(.mkdir) }
                Button(trash == nil ? "Корзина этой папки" : "Вернуться к файлам") {
                    if trash != nil { trash = nil; return }
                    manager.run {
                        let bin: ZKeen.Trash = try await manager.api.read("usb-manager", ["action": "trash-list", "volume": disk, "path": folder.path])
                        trash = bin.entries.filter { item in
                            ZKeen.validName(item.name) && ZKeen.hex(item.stamp,64) && item.id != nil && item.partial != true
                        }
                    }
                }
            }
        } header: { Text(volume.name + " /" + folder.path).textCase(nil) }
        footer: { Text("Передача по одному файлу до 2 ГиБ. Оставьте экран открытым до завершения.") }
    }

    @ViewBuilder private func contents(_ folder: ZKeen.Folder) -> some View {
        if let trash {
            Section("Корзина") {
                if trash.isEmpty { Text("Нет доступных файлов для восстановления") }
                ForEach(trash, id: \.stamp) { item in
                    Button("Восстановить · " + item.name) { ask(.restore, item) }
                }
            }
        } else if !folder.setup {
            Section("Файлы") {
                if folder.offset > 0 { Button("Назад") { open(disk, folder.path, folder.offset - 128) } }
                if folder.entries.isEmpty { Text("Нет файлов") }
                ForEach(folder.entries, id: \.stamp) { item in
                    HStack {
                        Button {
                            manager.run {
                                if item.dir {
                                    try await load(disk, ZKeen.join(folder.path, item.name), 0)
                                } else {
                                    let url = try await manager.api.download(item, volume: disk, folder: folder.path)
                                    export = ZExportedFile(url)
                                }
                            }
                        } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(item.name)
                                    if !item.dir { Text(size(item.size)).font(.caption).foregroundStyle(.secondary) }
                                }
                            } icon: { Image(systemName: item.dir ? "folder" : "arrow.down.doc") }
                        }.buttonStyle(.borderless)
                        Spacer()
                        Menu {
                            Button("Переименовать") { ask(.rename, item, item.name) }
                            Button("В корзину", role: .destructive) { ask(.trash, item) }
                        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                        .accessibilityLabel("Действия с " + item.name)
                    }
                }
                if folder.truncated { Button("Далее") { open(disk, folder.path, folder.next) } }
            }
        }
    }

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    private func open(_ id: String, _ path: String, _ page: Int = 0) {
        manager.run { try await load(id, path, page) }
    }
    private func load(_ id: String, _ path: String, _ page: Int) async throws {
        let value: ZKeen.Folder = try await manager.api.read("usb-manager", ["action": "list", "volume": id, "path": path, "offset": page])
        directory = try value.checked(id, path, page)
        disk = id
        trash = nil
    }
    private func ask(_ title: FileAction, _ row: ZKeen.Entry? = nil, _ value: String = "") {
        action = title
        selected = row
        name = value
        prompt = true
    }

    private func apply() {
        guard let folder = directory, !disk.isEmpty else { return }
        let params = (action, selected, name, document)
        document = nil
        manager.run {
            let (operation, row, value, file) = params
            if operation == .upload, let file {
                defer { withExtendedLifetime(file) {} }
                try await manager.api.upload(file.url, volume: disk, folder: folder.path, space: folder.free)
            } else {
                var fields: [String: Any] = ["volume": disk, "path": folder.path]
                var route = "usb-manager"
                switch operation {
                case .prepare:
                    fields = ["volume": disk, "confirm": true]
                    route = "share-usb-prepare"
                case .mkdir:
                    _ = try ZKeen.join(folder.path, value)
                    fields["action"] = "mkdir"; fields["name"] = value
                case .restore:
                    guard let row, let id = row.id else { throw ZKeenError.changed }
                    fields["action"] = "restore"; fields["stamp"] = row.stamp
                    fields["id"] = id; fields["confirm"] = true
                case .trash, .rename:
                    guard let row else { throw ZKeenError.changed }
                    fields["path"] = try ZKeen.join(folder.path, row.name)
                    fields["stamp"] = row.stamp
                    if operation == .trash {
                        fields["action"] = "trash"; fields["confirm"] = true
                    } else {
                        fields["action"] = "move"; fields["destination"] = try ZKeen.join(folder.path, value)
                    }
                default: throw ZKeenError.invalid
                }
                let done: ZKeen.Acknowledgement = try await manager.api.read(route, fields)
                guard done.ok else { throw ZKeenError.pending }
            }
            manager.notice = "Готово"
            try await load(disk, folder.path, 0)
        }
    }
}
#endif
