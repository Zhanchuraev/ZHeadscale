import Foundation
import Combine

@MainActor
final class H2TAdminStore: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var nodes: [H2TAdminNode] = [] {
        didSet {
            var index = [String: Int]()
            for (position, node) in nodes.enumerated() {
                for address in node.ipAddresses ?? [] where index[address] == nil {
                    index[address] = position
                }
            }
            positionsByIP = index
            titlesByIP = index.mapValues { nodes[$0].title }
        }
    }
    private var positionsByIP: [String: Int] = [:]
    private(set) var titlesByIP: [String: String] = [:]
    @Published private(set) var users: [H2TAdminUser] = []
    @Published private(set) var server = ""
    @Published var errorMessage = ""
    @Published var refreshError = ""
    @Published var notice = ""
    private var api: H2THeadscaleAdminAPI?
    private let vault = H2TAdminCredentialVault()
    private let clock = ContinuousClock()
    private var refreshedAt: ContinuousClock.Instant?
    private var generation = 0
    #if os(iOS)
    private var activeServer: String?
    private var managedServer: String?
    #endif

    init() {
        do {
            if let saved = try vault.load() {
                api = try H2THeadscaleAdminAPI(server: saved.server, apiKey: saved.apiKey)
                server = saved.server
                #if os(iOS)
                managedServer = H2TServerAddress.normalize(saved.controlURL ?? saved.server)
                #endif
                enabled = true
            }
        } catch { errorMessage = error.localizedDescription }
    }

    #if os(iOS)
    func setActiveServer(_ address: String) {
        let next = H2TServerAddress.normalize(address)
        guard next != activeServer else { return }
        activeServer = next
        generation += 1
        nodes = []
        users = []
        notice = ""
        refreshError = ""
        refreshedAt = nil
        errorMessage = ""
        enabled = api != nil && (next == nil || managedServer == next)
    }

    var suggestedManagementAddress: String { enabled ? server : (activeServer ?? server) }
    #else
    var suggestedManagementAddress: String { server }
    #endif

    // No visible admin state or stored key is changed until both API reads and
    // secure storage succeed. A rejected replacement preserves the old setup.
    func connect(server address: String, key: String) async -> Bool {
        guard !busy else { return false }
        busy = true
        errorMessage = ""
        defer { busy = false }
        let token = generation
        do {
            let candidate = try H2THeadscaleAdminAPI(server: address, apiKey: key)
            async let loadedNodes = candidate.nodes()
            async let loadedUsers = candidate.users()
            let (newNodes, newUsers) = try await (loadedNodes, loadedUsers)
            guard token == generation else { return false }
            #if os(iOS)
            let bound = activeServer ?? H2TServerAddress.normalize(candidate.baseURL.absoluteString)
            #else
            let bound: String? = nil
            #endif
            try vault.save(H2TAdminCredentials(server: candidate.baseURL.absoluteString,
                apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines), controlURL: bound))
            api = candidate
            server = candidate.baseURL.absoluteString
            #if os(iOS)
            managedServer = bound
            #endif
            publish(newNodes, newUsers)
            enabled = true
            notice = "Доступ администратора подключён."
            return true
        } catch {
            guard token == generation else { return false }
            errorMessage = (enabled ? "Не удалось сохранить новый доступ администратора. " : "") + error.localizedDescription
            return false
        }
    }

    func disconnect() {
        do {
            try vault.remove()
            generation += 1
            api = nil
            server = ""
            #if os(iOS)
            managedServer = nil
            #endif
            refreshedAt = nil
            enabled = false
            nodes = []
            users = []
            errorMessage = ""
            refreshError = ""
            notice = ""
        } catch { errorMessage = error.localizedDescription }
    }

    private func publish(_ newNodes: [H2TAdminNode], _ newUsers: [H2TAdminUser]) {
        let sorted = newNodes.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if nodes != sorted { nodes = sorted }
        if users != newUsers { users = newUsers }
        refreshedAt = clock.now
        if !refreshError.isEmpty { refreshError = "" }
    }

    private func load(_ api: H2THeadscaleAdminAPI, generation token: Int) async throws {
        async let loadedNodes = api.nodes()
        async let loadedUsers = api.users()
        let (newNodes, newUsers) = try await (loadedNodes, loadedUsers)
        guard token == generation else { return }
        publish(newNodes, newUsers)
    }

    func refresh(force: Bool = false) {
        guard enabled, !busy else { return }
        if !force, let refreshedAt, refreshedAt.duration(to: clock.now) < .seconds(15) { return }
        Task { await refreshNow() }
    }

    // Pull-to-refresh must keep its spinner until the server actually responds.
    func refreshNow() async {
        guard enabled, !busy, let api, !Task.isCancelled else { return }
        busy = true
        refreshedAt = clock.now
        let token = generation
        defer { busy = false }
        do {
            try await load(api, generation: token)
        } catch {
            if token == generation, !Task.isCancelled { refreshError = error.localizedDescription }
        }
    }

    func node(for addresses: [String]) -> H2TAdminNode? {
        guard enabled else { return nil }
        guard let position = addresses.compactMap({ positionsByIP[$0] }).min() else { return nil }
        return nodes[position]
    }

    func perform(_ success: String, operation: @escaping (H2THeadscaleAdminAPI) async throws -> Void) {
        guard enabled, !busy, let api else { return }
        guard refreshError.isEmpty else {
            errorMessage = "Сначала обновите данные сервера."
            return
        }
        busy = true
        errorMessage = ""
        notice = ""
        let token = generation
        Task {
            defer { busy = false }
            do {
                guard token == generation else { return }
                try await operation(api)
                guard token == generation else { return }
                // Keep the successful mutation distinct from a refresh failure:
                // do not invite users to repeat an approval or deletion.
                notice = success
                do {
                    try await load(api, generation: token)
                } catch {
                    guard token == generation else { return }
                    refreshError = "Действие выполнено. Список устарел. " + error.localizedDescription
                }
            } catch { if token == generation { errorMessage = error.localizedDescription } }
        }
    }
}
