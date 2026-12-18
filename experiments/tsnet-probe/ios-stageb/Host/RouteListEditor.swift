import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
private struct RouteTextFile: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String
    init(_ text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let value = String(data: data, encoding: .utf8) else { throw H2TCatalogError("Нужен текст UTF-8.") }
        text = value
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

@MainActor
struct H2TRouteListEditor: View {
    private let original: H2TSiteList
    private let save: (H2TSiteList) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var text: String
    @State private var importing = false
    @State private var exporting = false
    @State private var reading = false
    @State private var confirmReplace = false
    @State private var error = ""
    @FocusState private var typing: Bool

    init(list: H2TSiteList, save: @escaping (H2TSiteList) throws -> Void) {
        original = list
        self.save = save
        // The editor is a private draft. Cancel must never touch a live route.
        _name = State(initialValue: list.name)
        _text = State(initialValue: list.entries.joined(separator: "\n"))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Имя списка") {
                    TextField("Например, YouTube", text: $name)
                        .autocorrectionDisabled()
                }
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 230)
                        .font(.callout.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .focused($typing)
                        .accessibilityLabel("Домены, IP-адреса и подсети")
                    if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.red) }
                } header: {
                    Text("Домены, IPv4 и IPv6")
                } footer: {
                    Text("По одной записи в строке или через запятую. Для обычной публикации поддомены укажите отдельно. При доступе к спискам они также обнаруживаются по DNS. Например, youtube.com, i.ytimg.com или 64.15.112.0/20. IPv6 сохраняется только в списке.")
                }
                Section {
                    Button {
                        typing = false
                        if text.isEmpty { importing = true } else { confirmReplace = true }
                    } label: {
                        Label(reading ? "Читаю файл…" : "Загрузить из TXT", systemImage: "square.and.arrow.down")
                    }
                    .confirmationDialog("Заменить содержимое списком из файла?", isPresented: $confirmReplace, titleVisibility: .visible) {
                        Button("Выбрать файл") { importing = true }
                        Button("Отмена", role: .cancel) {}
                    }
                    Button {
                        typing = false
                        exporting = true
                    } label: { Label("Сохранить в TXT", systemImage: "square.and.arrow.up") }
                        .disabled(text.isEmpty)
                } footer: {
                    Text("Подходит файл из TailscaleKeen → Маршруты DNS → Скачать. При загрузке список не публикуется.")
                }
            }
            .disabled(reading)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(original.entries.isEmpty ? "Новый список" : "Список маршрутов")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { commit() }.disabled(reading)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Готово") { typing = false }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText], allowsMultipleSelection: false) { result in
                do {
                    if let url = try result.get().first { load(url) }
                } catch { self.error = error.localizedDescription }
            }
            .fileExporter(isPresented: $exporting, document: RouteTextFile(text),
                          contentType: .plainText, defaultFilename: filename) { result in
                if case .failure(let failure) = result { error = failure.localizedDescription }
            }
        }
    }

    private var filename: String {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
        return safe.isEmpty ? "routes" : safe
    }

    private func commit() {
        typing = false
        do {
            var list = original
            list.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            list.entries = try H2TRouteCatalog.parse(text)
            if !list.publishable { list.selected = false }
            try save(list)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    private func load(_ url: URL) {
        reading = true
        error = ""
        Task {
            defer { reading = false }
            do {
                let content = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let meta = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard url.isFileURL, meta.isRegularFile == true, meta.isSymbolicLink != true else {
                        throw H2TCatalogError("Выберите обычный текстовый файл.")
                    }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let bytes = try handle.read(upToCount: H2TRouteCatalog.maxBytes + 1) ?? Data()
                    guard bytes.count <= H2TRouteCatalog.maxBytes,
                          let raw = String(data: bytes, encoding: .utf8) else {
                        throw H2TCatalogError("Нужен TXT в кодировке UTF-8 до 512 КБ.")
                    }
                    return try H2TRouteCatalog.parse(raw).joined(separator: "\n")
                }.value
                if name.isEmpty { name = String(url.deletingPathExtension().lastPathComponent.prefix(64)) }
                text = content
            } catch { self.error = error.localizedDescription }
        }
    }
}
#endif
