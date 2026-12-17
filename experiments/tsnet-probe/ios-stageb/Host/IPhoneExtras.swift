import SwiftUI
import Network

private struct SavedService: Codable, Identifiable {
    let id: UUID
    var name: String
    var url: URL
}

private struct PeerBookmark: Codable {
    var pinned = false
    var services: [SavedService] = []
}

// Address and display name can change. Key bookmarks by server and stable peer ID.
private struct Bookmarks: DynamicProperty {
    @AppStorage("peerBookmarks.v1") var bytes = Data()
    typealias Records = [String: [String: PeerBookmark]]
    var records: Records { (try? JSONDecoder().decode(Records.self, from: bytes)) ?? [:] }

    func read(scope: String, id: String) -> PeerBookmark {
        records[scope]?[id] ?? PeerBookmark()
    }

    func edit(scope: String, id: String, _ update: (inout PeerBookmark) -> Void) {
        guard !scope.isEmpty, !id.isEmpty else { return }
        var all = records
        var item = all[scope]?[id] ?? PeerBookmark()
        update(&item)
        if item.pinned || !item.services.isEmpty { all[scope, default: [:]][id] = item }
        else { all[scope]?.removeValue(forKey: id) }
        if let data = try? JSONEncoder().encode(all) { bytes = data }
    }
}

struct H2TPeerBookmarks: View {
    @ObservedObject var vpn: H2TVPNController
    let device: H2TDevice
    private var bookmarks = Bookmarks()

    init(vpn: H2TVPNController, device: H2TDevice) {
        self.vpn = vpn
        self.device = device
    }

    @State private var adding = false
    @State private var name = ""
    @State private var address = ""
    private var scope: String { vpn.bookmarkScope }
    private var item: PeerBookmark { bookmarks.read(scope: scope, id: device.id) }
    private var validURL: URL? {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false,
              parts.password == nil, parts.user == nil else { return nil }
        return parts.url
    }

    var body: some View {
        Section("Избранное") {
            Button {
                bookmarks.edit(scope: scope, id: device.id) { $0.pinned.toggle() }
            } label: {
                Label(item.pinned ? "Убрать с главного экрана" : "Закрепить на главном экране", systemImage: item.pinned ? "pin.slash" : "pin")
            }.disabled(scope.isEmpty)
            ForEach(item.services) { link in
                HStack {
                    Link(link.name, destination: link.url)
                    Spacer()
                    Button(role: .destructive) {
                        bookmarks.edit(scope: scope, id: device.id) { $0.services.removeAll { $0.id == link.id } }
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).accessibilityLabel("Удалить " + link.name)
                }
            }
            if adding {
                TextField("Название сервиса", text: $name)
                TextField("https://", text: $address).h2tInput(url: true)
                HStack {
                    Button("Отмена") { adding = false }
                    Spacer()
                    Button("Сохранить ссылку") {
                        guard let url = validURL else { return }
                        bookmarks.edit(scope: scope, id: device.id) { $0.services.append(SavedService(id: UUID(), name: name, url: url)) }
                        adding = false
                    }.disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || validURL == nil)
                }.buttonStyle(.borderless)
            } else {
                Button("Добавить ссылку на сервис") { address = ""; name = ""; adding = true }.disabled(scope.isEmpty)
            }
        }
    }
}

#if os(iOS)
struct ZPinnedIDs: DynamicProperty {
    private var bookmarks = Bookmarks()
    var bytes: Data { bookmarks.bytes }
    func toggle(_ id: String, server: String) {
        bookmarks.edit(scope: server, id: id) { $0.pinned.toggle() }
    }
    func forServer(_ server: String) -> Set<String> {
        Set((bookmarks.records[server] ?? [:]).compactMap { $0.value.pinned ? $0.key : nil })
    }
}
#endif

struct H2TPinnedDevices: View {
    @ObservedObject var vpn: H2TVPNController
    private var bookmarks = Bookmarks()

    init(vpn: H2TVPNController) {
        self.vpn = vpn
    }

    private var pinned: [H2TDevice] {
        let records = bookmarks.records[vpn.bookmarkScope] ?? [:]
        return vpn.devices.filter { records[$0.id]?.pinned == true }
    }
    var body: some View {
        if vpn.running {
            VStack(alignment: .leading, spacing: 8) {
                Text("Закреплённые устройства").font(.headline)
                if pinned.isEmpty {
                    Text("Откройте устройство и нажмите «Закрепить на главном экране».")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(pinned) { peer in
                        NavigationLink {
                            H2TPeerDetailView(vpn: vpn, device: peer)
                        } label: { H2TDeviceRow(device: peer) }.buttonStyle(.plain)
                    }
                }
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}

#if os(iOS)
struct H2TShareReport: UIViewControllerRepresentable {
    let text: String
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

#endif

@MainActor
private final class PrinterProbe: ObservableObject {
    @Published var names: [String] = []
    @Published var discovery = ""
    @Published var reachability = ""
    private var browsers: [NWBrowser] = []
    private var found: [String: Set<String>] = [:]
    private var connection: NWConnection?
    private var generation = UUID()

    func cancel() {
        generation = UUID()
        browsers.forEach { $0.cancel() }
        browsers = []
        connection?.cancel()
        connection = nil
    }

    func run(host: String, port: UInt16) {
        cancel()
        let token = generation
        names = []; found = [:]; discovery = "Ищу принтеры AirPrint…"; reachability = ""
        for type in ["_ipp._tcp", "_ipps._tcp"] {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browsers.append(browser)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let names: [String] = results.compactMap {
                    if case let .service(name, _, _, _) = $0.endpoint { return name }
                    return nil
                }
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.found[type] = Set(names)
                    self.names = Set(self.found.values.flatMap { $0 }).sorted()
                }
            }
            browser.stateUpdateHandler = { [weak self] state in
                switch state {
                case .waiting, .failed:
                    Task { @MainActor in
                        guard let self, self.generation == token else { return }
                        self.discovery = "Поиск недоступен. Проверьте Wi-Fi и разрешение на доступ к локальной сети."
                    }
                default: break
                }
            }
            browser.start(queue: .main)
        }
        if !host.isEmpty, let port = NWEndpoint.Port(rawValue: port) {
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            self.connection = connection
            reachability = "Проверяю сервер печати…"
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    switch state {
                    case .ready:
                        self.reachability = "Соединение по TCP установлено."
                        self.connection?.cancel(); self.connection = nil
                    case .failed:
                        self.reachability = "Не удалось подключиться к серверу на указанном порту."
                        self.connection?.cancel(); self.connection = nil
                    default: break
                    }
                }
            }
            connection.start(queue: .main)
        }
        Task {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard generation == token else { return }
            if !names.isEmpty { discovery = "Найдено очередей печати · \(names.count)" }
            else if discovery.hasPrefix("Поиск") { discovery = "В сети не найдено объявленных очередей печати." }
            if connection != nil { reachability = "Сервер печати не ответил вовремя." }
            cancel()
        }
    }
}

struct H2TPrinterDiagnostics: View {
    @StateObject private var probe = PrinterProbe()
    @State private var host = ""
    @State private var port = "9164"
    var body: some View {
        Form {
            Section("Поиск AirPrint") {
                Text("Показывает принтеры, доступные в текущей сети.").font(.footnote)
                if !probe.discovery.isEmpty { Text(probe.discovery) }
                ForEach(probe.names, id: \.self) { Text($0) }
            }
            Section("Сервер печати (необязательно)") {
                TextField("Имя или IP-адрес", text: $host).h2tInput()
                #if os(macOS)
                TextField("Порт", text: $port)
                #else
                TextField("Порт", text: $port).keyboardType(.numberPad)
                #endif
                if !probe.reachability.isEmpty { Text(probe.reachability) }
            }
            Button("Проверить принтеры") {
                probe.run(host: host.trimmingCharacters(in: .whitespacesAndNewlines), port: UInt16(port) ?? 9164)
            }.disabled(!host.isEmpty && (UInt16(port) ?? 0) == 0)
        }.navigationTitle("Диагностика принтеров").onDisappear { probe.cancel() }
    }
}

#if os(iOS)
import AppIntents

@available(iOS 16, *)
struct H2TConnectIntent: AppIntent {
    static let title: LocalizedStringResource = "Подключить ZHeadscale"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let vpn = H2TVPNController.shared
        try await vpn.prepareForShortcut()
        if vpn.running { return .result(dialog: "VPN уже подключён.") }
        let defaults = UserDefaults.standard
        let ok = await withCheckedContinuation { continuation in
            vpn.connect(controlURL: defaults.string(forKey: "headscaleControlURL") ?? H2TConfig.defaultControlURL,
                        hostname: defaults.string(forKey: "headscaleNodeName") ?? "head-to-tail-ios") {
                continuation.resume(returning: $0)
            }
        }
        return .result(dialog: ok ? "Запрос на подключение отправлен." : "Не удалось запустить VPN.")
    }
}

@available(iOS 16, *)
struct H2TPauseIntent: AppIntent {
    static let title: LocalizedStringResource = "Приостановить ZHeadscale"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let vpn = H2TVPNController.shared
        try await vpn.prepareForShortcut()
        if vpn.connectionPaused { return .result(dialog: "VPN уже приостановлен.") }
        let ok = await withCheckedContinuation { continuation in
            vpn.disconnect { continuation.resume(returning: $0) }
        }
        return .result(dialog: ok ? "Автоподключение приостановлено." : "Не удалось приостановить VPN.")
    }
}

@available(iOS 16, *)
struct H2TShortcutProfile: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Профиль сети"
    static let defaultQuery = H2TProfileQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

@available(iOS 16, *)
struct H2TProfileQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [H2TShortcutProfile] {
        try await suggestedEntities().filter { identifiers.contains($0.id) }
    }
    func suggestedEntities() async throws -> [H2TShortcutProfile] {
        try H2TProfileDocument.load(from: .standard).profiles.map { .init(id: $0.id, name: $0.name) }
    }
}

@available(iOS 16, *)
struct H2TApplyProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Применить профиль ZHeadscale"
    static let openAppWhenRun = true
    @Parameter(title: "Профиль") var profile: H2TShortcutProfile
    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let vpn = H2TVPNController.shared
        try await vpn.prepareForShortcut()
        let ok = vpn.applyNetworkProfile(id: profile.id)
        return .result(dialog: ok ? "Профиль выбран до возобновления автоматического режима." : "Не удалось сохранить профиль.")
    }
}

@available(iOS 16, *)
struct H2TShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: H2TConnectIntent(), phrases: ["Подключиться через \(.applicationName)"], shortTitle: "Подключить VPN", systemImageName: "lock.shield")
        AppShortcut(intent: H2TPauseIntent(), phrases: ["Приостановить \(.applicationName)"], shortTitle: "Приостановить VPN", systemImageName: "pause.circle")
        AppShortcut(intent: H2TApplyProfileIntent(), phrases: ["Применить профиль в \(.applicationName)"], shortTitle: "Применить профиль", systemImageName: "wifi")
    }
}
#endif
