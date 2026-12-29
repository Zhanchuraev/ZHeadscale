import SwiftUI
import Combine
import Charts
#if os(macOS)
import AppKit
#else
import NetworkExtension
#endif

enum H2TConfig {
    static let defaultControlURL = ""
    static var extensionID: String { (Bundle.main.bundleIdentifier ?? "dev.headtotail.ios") + ".PacketTunnel" }
}

private struct H2TSnapshot: Decodable {
    let ok: Bool
    let error: String?
    let devices: [H2TDevice]?
    let exitNodeID: String?
    let hostname: String?
    let rxBytes: Int64?
    let txBytes: Int64?
    let dnsDomains: [String]?
    let dnsServers: [String]?
    let magicDNS: Bool?
}

struct H2TRateSample: Identifiable {
    let id = UUID()
    let timestamp: Date
    let download: Double
    let upload: Double
}

private struct H2TPing: Decodable {
    let ip: String
    let latencyMS: Double
    let path: String
    let derp: String?
}

private struct H2TReply: Decodable {
    let ok: Bool
    let error: String?
    let snapshot: H2TSnapshot?
    let ping: H2TPing?
}

#if !os(macOS)
@MainActor
final class H2TVPNController: ObservableObject {
    static let shared = H2TVPNController()
    @Published var state = "Загружаю профили VPN…"
    @Published var details = ""
    @Published var connectedIP = ""
    @Published var registrationURL: URL?
    @Published var busy = false
    @Published var active = false
    @Published var running = false
    @Published var devices: [H2TDevice] = []
    @Published private(set) var hasLoadedDevices = false
    @Published var hostname = ""
    @Published var exitNodeID = ""
    @Published var managementError = ""
    @Published var managementBusy = false
    @Published var pingResults: [String: String] = [:]
    @Published var pingBusy: Set<String> = []
    @Published var rxBytes: Int64 = 0
    @Published var txBytes: Int64 = 0
    @Published var downloadBytesPerSecond: Int64 = 0
    @Published var uploadBytesPerSecond: Int64 = 0
    @Published var rateHistory: [H2TRateSample] = []
    @Published var dnsDomains: [String] = []
    @Published var dnsServers: [String] = []
    @Published private(set) var profileDocument: H2TProfileDocument?
    @Published private(set) var appliedProfile = ""
    @Published private(set) var profileReason = ""
    @Published private(set) var profileNetwork = ""
    @Published private(set) var appliedProfileRevision = ""
    @Published private(set) var profileStatus = ""
    @Published private(set) var profileExitUnavailable = false
    @Published private(set) var profileError = ""
    @Published var localJITEnabled = false
    @Published var localJITActive = false
    @Published var onDemandEnabled = false
    @Published var connectionPaused = false
    @Published var observedSSID = ""
    @Published private(set) var localWiFiSubnet: String?
    @Published private(set) var localNetworks: [H2TLocalNetwork] = []
    @Published private(set) var advertisedSubnet = ""
    @Published private(set) var providerUnavailable = false
    @Published private(set) var retryingConnection = false
    private var runtimeFailures = 0
    private var preferLocalChannel = false
    private var retryID: UUID?
    private var retryProgress = H2TRetryProgress()
    private var statusID: UUID?
    private var pendingDelivery: String?
    private var pendingError = ""
    @Published private(set) var installedExternal: [String]?
    @Published private(set) var wifiGatewayStatus = "Выключено"
    @Published private(set) var gatewayPhase = H2TGatewayPhase.disabled
    @Published var publicIP = ""
    @Published var publicIPError = ""
    @Published var publicIPBusy = false
    @Published var publicIPCheckedAt: Date?
    @Published var recoveryStatus = ""
    @Published var recoveryLastCheck = ""
    @Published private(set) var diagnosis: ZDisconnectDiagnosis?
    private var diagnosisID = UUID()
    private var beforeStop = (warning: false, unavailable: false, starting: false)
    @Published private(set) var incidentCount = 0
    @Published private(set) var networkWarning = false
    @Published private(set) var lastIncidentSeconds: Int?
    @Published var recoveryEvents: [String] = []
    @Published var recoveryCheckedAt: Date?
    @Published var diagnosticsRunning = false
    @Published var diagnosticResults: [H2TDiagnosticResult] = []
    @Published var diagnosticsCheckedAt: Date?
    @Published private(set) var recoveryNextCheck: Date?
    @Published private(set) var recoveryLastSuccess: Date?
    @Published private(set) var recoveryExitUnavailable = false
    var bookmarkScope: String {
        guard let raw = (manager?.protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration?["controlURL"] as? String,
              var parts = URLComponents(string: raw), let host = parts.host else { return "" }
        parts.host = host.lowercased()
        parts.query = nil; parts.fragment = nil
        return parts.string?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
    }
    private var publicIPRequestedAt = Date.distantPast

    private var manager: NETunnelProviderManager?
    private let preferences = UserDefaults.standard
    @Published private(set) var autoConnectPreferred = true
    @Published private var updatingOnDemand = false
    @Published private var controlInProgress = false
    private var profileRead = UUID()
    var savingAutoConnect: Bool { updatingOnDemand || syncingPreferences || controlInProgress }
    @Published private var syncingPreferences = false
    private var preferencesChanged = false
    private var notification: NSObjectProtocol?
    private var lastStats: ZTrafficSample?
    private var pings: [String: UUID] = [:]
    @Published private var runtimeConnected = false
    @Published private(set) var exitPhaseStart: Date?
    var reconnecting: Bool { systemStatus == .reasserting }
    var tunnelReady: Bool {
        running && runtimeConnected && !reconnecting && !providerUnavailable &&
            !connectedIP.isEmpty && recoveryStatus != "Ожидаю сеть"
    }

    private func clearPeerState() {
        statusID = nil
        runtimeConnected = false
        exitPhaseStart = nil
        pings.removeAll()
        if !pingResults.isEmpty { pingResults = [:] }
        if !pingBusy.isEmpty { pingBusy = [] }
        if !devices.isEmpty { devices = [] }
        if hasLoadedDevices { hasLoadedDevices = false }
        hostname = ""
        dnsDomains = []
        dnsServers = []
        managementError = ""
        invalidateNetworkChecks()
        recoveryStatus = ""
        recoveryEvents = []
        recoveryLastCheck = ""
        incidentCount = 0
        networkWarning = false
        lastIncidentSeconds = nil
        recoveryCheckedAt = nil
        recoveryNextCheck = nil
        recoveryLastSuccess = nil
        recoveryExitUnavailable = false
    }

    private var publicIPTask: Task<Void, Never>?

    private func invalidateNetworkChecks() {
        publicIPTask?.cancel()
        publicIPTask = nil
        if publicIPBusy { publicIPBusy = false }
        if !publicIP.isEmpty { publicIP = "" }
        if !publicIPError.isEmpty { publicIPError = "" }
        if publicIPCheckedAt != nil { publicIPCheckedAt = nil }
        publicIPRequestedAt = .distantPast
        diagnosticTask?.cancel()
        diagnosticTask = nil
        if !diagnosticResults.isEmpty { diagnosticResults = [] }
        if diagnosticsCheckedAt != nil { diagnosticsCheckedAt = nil }
        if diagnosticsRunning { diagnosticsRunning = false }
    }

    private var diagnosticTask: Task<Void, Never>?
    private var systemStatus: NEVPNStatus = .invalid
    private var runtimeRequest: (id: UUID, started: TimeInterval)?
    private var lastProviderReply: TimeInterval = -.infinity
    private var startupAttempt: UUID?
    private var startupReceiver: H2TStartupReceiver?
    private var startupFailure: String?
    private var heardFromStartup = false
    @Published private(set) var recoveryEpoch = ""

    init() {
        autoConnectPreferred = preferences.object(forKey: "autoConnectPreferred") as? Bool ?? true
        localJITEnabled = preferences.bool(forKey: "localJITEnabled")
        connectionPaused = preferences.bool(forKey: "connectionPaused")
        readProfiles(from: preferences)
        notification = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateConnectionState() }
        }
        reloadProfile()
    }

    deinit {
        if let notification { NotificationCenter.default.removeObserver(notification) }
    }

    private func preferredProfile(_ profiles: [NETunnelProviderManager], server: String? = nil) -> NETunnelProviderManager? {
        let matches = profiles.filter {
            guard let provider = $0.protocolConfiguration as? NETunnelProviderProtocol,
                  provider.providerBundleIdentifier == H2TConfig.extensionID else { return false }
            guard let server else { return true }
            return (provider.providerConfiguration?["controlURL"] as? String).flatMap(H2TServerAddress.normalize) == server
        }
        return matches.first { [.connected, .reasserting].contains($0.connection.status) }
            ?? matches.first { $0.connection.status == .connecting } ?? matches.first
    }

    func reloadProfile() {
        guard !controlInProgress else { return }
        let ticket = UUID()
        profileRead = ticket
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, error in
            Task { @MainActor in
                guard let self, self.profileRead == ticket, !self.controlInProgress else { return }
                if let error {
                    self.state = "Не удалось загрузить профили VPN"
                    self.details = error.localizedDescription
                    return
                }
                guard !self.retryingConnection else { return }
                self.manager = self.preferredProfile(managers ?? [])
                self.loadHostPreferences()
                self.updateConnectionState()
                self.onDemandEnabled = self.manager?.isOnDemandEnabled ?? false
                self.flushPreferences()
            }
        }
    }

    func setAutoConnect(_ enabled: Bool) {
        guard !busy, !savingAutoConnect else { return }
        autoConnectPreferred = enabled
        preferences.set(enabled, forKey: "autoConnectPreferred")
        guard let manager else { return }
        if enabled {
            if running && !connectionPaused { enableOnDemand(manager) }
            return
        }
        guard manager.isOnDemandEnabled else { return }
        updatingOnDemand = true
        manager.isOnDemandEnabled = false
        Task { @MainActor in
            do {
                try await manager.saveToPreferences()
                onDemandEnabled = false
            } catch {
                manager.isOnDemandEnabled = true
                autoConnectPreferred = true
                preferences.set(true, forKey: "autoConnectPreferred")
                managementError = "Не удалось отключить автоподключение. " + error.localizedDescription
            }
            updatingOnDemand = false
            flushPreferences()
        }
    }

    private func enableOnDemand(_ manager: NETunnelProviderManager, fromControl: Bool = false) {
        guard (!controlInProgress || fromControl), autoConnectPreferred, !updatingOnDemand, !syncingPreferences, !manager.isOnDemandEnabled else { return }
        updatingOnDemand = true
        let connect = NEOnDemandRuleConnect()
        connect.interfaceTypeMatch = .any
        manager.onDemandRules = [connect]
        manager.isOnDemandEnabled = true
        manager.isEnabled = true
        Task { @MainActor in
            defer {
                updatingOnDemand = false
                flushPreferences()
            }
            do {
                try await manager.saveToPreferences()
                if self.manager === manager { onDemandEnabled = true }
            } catch {
                manager.isOnDemandEnabled = false
                guard self.manager === manager else { return }
                autoConnectPreferred = false
                preferences.set(false, forKey: "autoConnectPreferred")
                managementError = "Автоподключение VPN: " + error.localizedDescription
            }
        }
    }

    private func updateConnectionState(restoreOnDemand: Bool = true) {
        defer {
            if !running && systemStatus != .connecting {
                ZHSActivityController.shared.reconcile(.make(connected: false, phase: "", exitID: "",
                    subnets: "", since: nil))
            }
        }
        guard let connection = manager?.connection else {
            clearPeerState()
            runtimeRequest = nil
            connectedIP = ""
            active = false
            running = false
            state = "Подключение не настроено"
            return
        }
        let previous = systemStatus
        systemStatus = connection.status
        if previous != systemStatus {
            diagnosisID = UUID()
            diagnosis = nil
            if previous != .disconnecting {
                beforeStop = (networkWarning || recoveryExitUnavailable || recoveryStatus == "Ожидаю сеть",
                              providerUnavailable, previous == .connecting)
            }
            runtimeRequest = nil
            if ![.connected, .reasserting].contains(systemStatus) {
                runtimeFailures = 0
                providerUnavailable = false
                retryingConnection = false
                retryID = nil
                statusID = nil
                preferLocalChannel = false
                localNetworks = []
                advertisedSubnet = ""
            }
            if systemStatus == .connecting && startupAttempt == nil {
                heardFromStartup = false
                startupFailure = nil
                lastProviderReply = ProcessInfo.processInfo.systemUptime
                registrationURL = nil
                details = "Ожидаю запуска VPN-расширения…"
            }
            if systemStatus == .connected || systemStatus == .reasserting {
                closeStartupReceiver()
                registrationURL = nil
            } else if [.disconnected, .invalid].contains(systemStatus),
                      [.connecting, .disconnecting, .connected, .reasserting].contains(previous) {
                closeStartupReceiver()
            }
        }
        switch connection.status {
        case .connected: active = true; running = true; state = "Подключено"
        case .connecting: active = true; running = false; state = "Подключаюсь…"
        case .reasserting: active = true; running = true; state = "Восстанавливаю соединение…"
        case .disconnecting: active = true; running = false; state = "Отключаю VPN…"
        case .disconnected: active = false; running = false; state = "Отключено"
        case .invalid: active = false; running = false; state = "Ошибка конфигурации VPN"
        @unknown default: active = false; running = false; state = "Неизвестное состояние VPN"
        }
        if restoreOnDemand, connection.status == .connected, let manager, !connectionPaused, !busy {
            enableOnDemand(manager)
        }
        if !running {
            if previous != systemStatus { clearPeerState() }
            exitNodeID = ""
            lastStats = nil
            rateHistory = []
            rxBytes = 0
            txBytes = 0
            downloadBytesPerSecond = 0
            uploadBytesPerSecond = 0
        }
        if !active {
            registrationURL = nil
            connectedIP = ""
            appliedProfile = ""
            observedSSID = ""
            localWiFiSubnet = nil
            gatewayPhase = .disabled
            installedExternal = nil
            profileNetwork = ""
            localJITActive = false
            recoveryEpoch = ""
            if previous != systemStatus && !connectionPaused && !busy {
                if #available(iOS 16, *) {
                    let identity = ObjectIdentifier(connection)
                    let ticket = diagnosisID
                    let observed = [.connected, .connecting, .reasserting, .disconnecting].contains(previous)
                    let signals = beforeStop
                    connection.fetchLastDisconnectError { [weak self] error in
                        Task { @MainActor in
                            guard let self, let current = self.manager?.connection, ObjectIdentifier(current) == identity, !self.active,
                                  self.diagnosisID == ticket, !self.busy, !self.connectionPaused else { return }
                            self.diagnosis = ZDisconnectDiagnosis.diagnose(
                                ZHSWidgetStore.lastStop(), observed: observed,
                                startup: signals.starting || self.startupFailure != nil,
                                warning: signals.warning, extensionMissing: signals.unavailable,
                                invalid: self.systemStatus == .invalid, errorCode: error.map { ($0 as NSError).code },
                                connectionError: error.map { ($0 as NSError).domain == NEVPNConnectionErrorDomain } ?? false)
                            self.details = self.startupFailure ?? "VPN отключён."
                        }
                    }
                }
            }
        } else if previous != systemStatus {
            refreshExtensionStatus()
        }
    }

    func prepareForShortcut() async throws {
        guard !busy, !savingAutoConnect else { throw H2TProfileUIError("Дождитесь применения настроек VPN.") }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        guard !busy, !savingAutoConnect else { throw H2TProfileUIError("Дождитесь применения настроек VPN.") }
        manager = preferredProfile(managers, server: configuredServerAddress)
        loadHostPreferences()
        onDemandEnabled = manager?.isOnDemandEnabled ?? false
        updateConnectionState(restoreOnDemand: false)
        refreshExtensionStatus()
    }

    func connect(controlURL: String, hostname: String, authKey: String = "", completion: ((Bool) -> Void)? = nil) {
        guard !busy, !savingAutoConnect else {
            details = "Дождитесь сохранения настроек VPN."
            completion?(false)
            return
        }
        let name = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = H2TServerAddress.normalize(controlURL), !name.isEmpty else {
            details = "Укажите адрес Headscale по HTTPS и имя устройства."
            completion?(false)
            return
        }
        busy = true
        diagnosisID = UUID()
        diagnosis = nil
        registrationURL = nil
        closeStartupReceiver()
        startupFailure = nil
        details = "Настраиваю VPN…"
        let selected = manager ?? NETunnelProviderManager()
        let previousProvider = selected.protocolConfiguration as? NETunnelProviderProtocol
        let previousSettings = previousProvider?.providerConfiguration
        let previousOnDemand = selected.isOnDemandEnabled
        let previousEnabled = selected.isEnabled
        let previousRules = selected.onDemandRules
        let previousTitle = selected.localizedDescription
        let previousAddress = configuredServerAddress ?? preferences.string(forKey: "activeHeadscaleSettingsAddress")

        Task { @MainActor in
            do {
                if previousOnDemand {
                    selected.isOnDemandEnabled = false
                    try await selected.saveToPreferences()
                }
                try await Self.stopTunnel(selected)
                H2TServerAddress.activatePreferences(for: address, previous: previousAddress, defaults: preferences)
                readProfiles(from: preferences)
                let provider = NETunnelProviderProtocol()
                provider.providerBundleIdentifier = H2TConfig.extensionID
                provider.serverAddress = H2TServerAddress.displayName(address)
                var settings: [String: Any] = ["controlURL": address, "hostname": name]
                settings[H2TControlChannel.configurationKey] = H2TControlChannel.newKey()
                settings[H2TVPNPreferences.configurationKey] = try H2TVPNPreferences(from: preferences).encode()
                if let legacy = previousSettings?["legacyControlURL"] as? String ?? previousSettings?["controlURL"] as? String {
                    settings["legacyControlURL"] = legacy
                }
                provider.providerConfiguration = settings
                selected.protocolConfiguration = provider
                selected.localizedDescription = "ZHeadscale"
                selected.isEnabled = true
                selected.isOnDemandEnabled = false
                try await selected.saveToPreferences()
                try await selected.loadFromPreferences()
                manager = selected
                onDemandEnabled = false
                let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
                var options = startReceivingRegistration(for: address)
                if !key.isEmpty { options["headscaleAuthKey"] = key as NSString }
                try selected.connection.startVPNTunnel(options: options.isEmpty ? nil : options)
                connectionPaused = false
                preferences.set(false, forKey: "connectionPaused")
                preferencesChanged = false
                pendingDelivery = nil
                if profileError == pendingError { profileError = "" }
                pendingError = ""
                managementError = ""
                systemStatus = .invalid
                runtimeRequest = nil
                lastProviderReply = ProcessInfo.processInfo.systemUptime
                recoveryEvents = []
                details = "Подключаюсь к серверу…"
                busy = false
                updateConnectionState()
                completion?(true)
            } catch {
                closeStartupReceiver()
                if let previousAddress, previousAddress != address {
                    H2TServerAddress.activatePreferences(for: previousAddress, previous: address, defaults: preferences)
                    readProfiles(from: preferences)
                }
                if let previousProvider {
                    selected.protocolConfiguration = previousProvider
                    selected.localizedDescription = previousTitle
                    selected.isEnabled = previousEnabled
                    selected.onDemandRules = previousRules
                    selected.isOnDemandEnabled = previousOnDemand
                    try? await selected.saveToPreferences()
                    try? await selected.loadFromPreferences()
                    manager = selected
                    onDemandEnabled = selected.isOnDemandEnabled
                }
                failure("Не удалось запустить VPN", error)
                completion?(false)
            }
        }
    }

    private func startReceivingRegistration(for address: String) -> [String: NSObject] {
        let attempt = UUID()
        startupAttempt = attempt
        heardFromStartup = false
        startupReceiver = try? H2TStartupReceiver { [weak self] event in
            guard let self, self.startupAttempt == attempt,
                  self.configuredServerAddress == address else { return }
            self.heardFromStartup = true
            self.lastProviderReply = ProcessInfo.processInfo.systemUptime
            switch event.phase {
            case .starting:
                if self.registrationURL == nil { self.details = "Подключаюсь к Headscale…" }
            case .registration:
                self.showRegistration(event.message)
            case .failed:
                self.startupFailure = event.message
                self.details = event.message
                self.registrationURL = nil
                self.closeStartupReceiver()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 95) { [weak self] in
            guard let self, self.startupAttempt == attempt else { return }
            self.closeStartupReceiver()
        }
        return startupReceiver?.options ?? [:]
    }

    private func closeStartupReceiver() {
        startupReceiver = nil
        startupAttempt = nil
    }

    private func showRegistration(_ address: String) {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return }
        registrationURL = url
        details = "Откройте регистрацию и подтвердите устройство в Headscale."
    }

    static func stopTunnel(_ profile: NETunnelProviderManager) async throws {
        let connection = profile.connection
        guard connection.status != .disconnected, connection.status != .invalid else { return }
        connection.stopVPNTunnel()
        for _ in 0..<80 {
            if connection.status == .disconnected || connection.status == .invalid { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw H2TProfileUIError("VPN ещё отключается. Повторите попытку через несколько секунд.")
    }

    private func loadHostPreferences() {
        if let address = configuredServerAddress {
            H2TServerAddress.activatePreferences(for: address,
                previous: preferences.string(forKey: "headscaleControlURL"), defaults: preferences)
        }
        readProfiles(from: preferences)
        if let provider = manager?.protocolConfiguration as? NETunnelProviderProtocol,
           let desired = try? H2TVPNPreferences(from: preferences) {
            let saved = (provider.providerConfiguration?[H2TVPNPreferences.configurationKey] as? Data)
                .flatMap { try? PropertyListDecoder().decode(H2TVPNPreferences.self, from: $0) }
            preferencesChanged = desired != saved
        }
    }

    var configuredServerAddress: String? {
        guard let provider = manager?.protocolConfiguration as? NETunnelProviderProtocol,
              let address = provider.providerConfiguration?["controlURL"] as? String else { return nil }
        return H2TServerAddress.normalize(address)
    }

    func disconnect(fromControl: Bool = false, completion: ((Bool) -> Void)? = nil) {
        guard (!controlInProgress || fromControl), !busy, !updatingOnDemand, !syncingPreferences, let manager else { completion?(false); return }
        busy = true
        let wasOnDemandEnabled = manager.isOnDemandEnabled
        manager.isOnDemandEnabled = false
        // An explicit disconnect must survive On Demand and app relaunches.
        // Retain the profile and extension state so reconnect uses the same node.
        Task { @MainActor in
            do {
                try await manager.saveToPreferences()
            } catch {
                manager.isOnDemandEnabled = wasOnDemandEnabled
                failure("Не удалось приостановить автоподключение", error)
                completion?(false)
                return
            }
            connectionPaused = true
            closeStartupReceiver()
            onDemandEnabled = false
            preferences.set(true, forKey: "connectionPaused")
            do {
                try await Self.stopTunnel(manager)
                busy = false
                details = "VPN отключён."
                updateConnectionState()
                flushPreferences()
                completion?(true)
            } catch {
                failure("Не удалось отключить VPN", error)
                completion?(false)
            }
        }
    }

    func refreshExtensionStatus() {
        guard !controlInProgress else { return }
        guard !retryingConnection || retryProgress.mayFetchRuntime else { return }
        guard active, systemStatus != .disconnecting, let server = configuredServerAddress else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if systemStatus == .connecting, startupReceiver != nil,
           now - lastProviderReply < 8 { return }
        if let runtimeRequest, now - runtimeRequest.started < 7 { return }
        if systemStatus == .connecting, registrationURL == nil,
           now - lastProviderReply > 20 {
            if heardFromStartup {
                details = "VPN-расширение запущено. Жду ответа Headscale."
            } else if startupReceiver == nil {
                details = "Для первой регистрации запустите VPN из ZHeadscale."
            } else {
                details = "Ожидаю запуска VPN-расширения…"
            }
        }
        let requestID = UUID()
        runtimeRequest = (requestID, now)
        sendMessage(["action": H2TVPNRuntime.messageAction, "server": server]) { [weak self] result in
            guard let self, self.runtimeRequest?.id == requestID else { return }
            self.runtimeRequest = nil
            guard self.configuredServerAddress == server, self.active else { return }
            guard let bytes = try? result.get(),
                  let report = try? JSONDecoder().decode(H2TVPNRuntime.self, from: bytes),
                  report.server == server else {
                if self.running {
                    self.runtimeFailures += 1
                    if self.runtimeFailures >= 2 || self.retryingConnection {
                        self.providerUnavailable = true
                        self.finishRetry()
                    }
                }
                return
            }
            let wasUnavailable = self.providerUnavailable
            self.runtimeFailures = 0
            if wasUnavailable { self.providerUnavailable = false }
            self.lastProviderReply = ProcessInfo.processInfo.systemUptime
            self.updateRuntime(report)
            if self.running && (wasUnavailable || self.retryingConnection) {
                if !self.retryingConnection { self.refreshDevices() }
                if self.pendingDelivery == server {
                    self.preferencesChanged = true
                    self.flushPreferences()
                }
            }
            if self.retryingConnection {
                self.retryProgress.receivedRuntime = true
                if self.retryProgress.finished { self.finishRetry() }
            }
        }
    }

    private func updateRuntime(_ report: H2TVPNRuntime) {
        let confirmed = report.phase == "connected" && !report.ip.isEmpty
        // An exit or network can change while the tunnel retains its IP.
        if recoveryEpoch != report.recoveryEpoch || connectedIP != report.ip ||
            (running && exitNodeID != report.exitID) || (runtimeConnected && !confirmed) {
            invalidateNetworkChecks()
        }
        if runtimeConnected != confirmed { runtimeConnected = confirmed }
        let current = confirmed && !report.fullTunnel && report.exitID.isEmpty &&
            report.gatewaySettled == true ? report.installedExternal : nil
        if installedExternal != current { installedExternal = current }
        if wifiGatewayStatus != report.gatewayStatus { wifiGatewayStatus = report.gatewayStatus }
        let nextGatewayPhase = report.gatewayPhase ?? .waiting
        if gatewayPhase != nextGatewayPhase { gatewayPhase = nextGatewayPhase }
        if gatewayPhase != .applying {
            let view = ZHSWidgetSnapshot.make(connected: running && report.phase == "connected" && !report.ip.isEmpty,
                phase: gatewayPhase.rawValue, exitID: report.exitID, subnets: report.advertisedSubnet ?? "",
                since: report.exitStartedAt, pausedAt: report.exitPausedAt,
                independent: (wifiGatewaySettings?["independentExit"] as? Bool) == true,
                warning: report.networkWarning == true, routeCount: current?.count ?? 0)
            let phaseStart = view.hasExitActivity ? view.timerStart : nil
            if exitPhaseStart != phaseStart { exitPhaseStart = phaseStart }
            let rechecking = running && exitRequested && report.exitID.isEmpty &&
                (gatewayPhase == .waiting || report.phase == "starting")
            if !controlInProgress { ZHSActivityController.shared.reconcile(view, rechecking: rechecking) }
        }
        let nextAppliedProfile = running ? report.profileName : ""
        if appliedProfile != nextAppliedProfile { appliedProfile = nextAppliedProfile }
        let nextProfileReason = running ? report.profileReason : ""
        if profileReason != nextProfileReason { profileReason = nextProfileReason }
        let startupFailure = !running && !connectionPaused && report.phase == "error" &&
            !report.profileStatus.isEmpty &&
            (report.requestedRevision == nil || report.requestedRevision == profileDocument?.revision.uuidString)
        let nextProfileNetwork = running || startupFailure ? report.profileNetwork : ""
        if profileNetwork != nextProfileNetwork { profileNetwork = nextProfileNetwork }
        let nextAppliedProfileRevision = running ? report.appliedRevision : ""
        if appliedProfileRevision != nextAppliedProfileRevision { appliedProfileRevision = nextAppliedProfileRevision }
        let nextProfileStatus = startupFailure ? "Последняя попытка подключения: " + report.profileStatus : report.profileStatus
        if profileStatus != nextProfileStatus { profileStatus = nextProfileStatus }
        let nextProfileExitUnavailable = (running || startupFailure) && report.profileExitUnavailable
        if profileExitUnavailable != nextProfileExitUnavailable { profileExitUnavailable = nextProfileExitUnavailable }
        let nextLocalJITActive = running && report.localJITActive
        if localJITActive != nextLocalJITActive { localJITActive = nextLocalJITActive }
        if connectedIP != report.ip { connectedIP = report.ip }
        if observedSSID != report.networkSSID { observedSSID = report.networkSSID }
        if localWiFiSubnet != report.localWiFiSubnet { localWiFiSubnet = report.localWiFiSubnet }
        let nextLocalNetworks = running ? (report.localNetworks ?? []) : []
        if localNetworks != nextLocalNetworks { localNetworks = nextLocalNetworks }
        let nextAdvertisedSubnet = running ? (report.advertisedSubnet ?? "") : ""
        if advertisedSubnet != nextAdvertisedSubnet { advertisedSubnet = nextAdvertisedSubnet }
        if recoveryEpoch != report.recoveryEpoch { recoveryEpoch = report.recoveryEpoch }
        if recoveryStatus != report.recoveryStatus { recoveryStatus = report.recoveryStatus }
        if recoveryLastCheck != report.recoveryLastCheck { recoveryLastCheck = report.recoveryLastCheck }
        if incidentCount != (report.incidentCount ?? 0) { incidentCount = report.incidentCount ?? 0 }
        if networkWarning != (report.networkWarning == true) { networkWarning = report.networkWarning == true }
        if lastIncidentSeconds != report.lastIncidentSeconds { lastIncidentSeconds = report.lastIncidentSeconds }
        if recoveryEvents != report.recoveryEvents { recoveryEvents = report.recoveryEvents }
        if recoveryCheckedAt != report.recoveryCheckedAt { recoveryCheckedAt = report.recoveryCheckedAt }
        if recoveryNextCheck != report.recoveryNextCheck { recoveryNextCheck = report.recoveryNextCheck }
        if recoveryLastSuccess != report.recoveryLastSuccess { recoveryLastSuccess = report.recoveryLastSuccess }
        let nextRecoveryExitUnavailable = running && report.recoveryExitUnavailable
        if recoveryExitUnavailable != nextRecoveryExitUnavailable { recoveryExitUnavailable = nextRecoveryExitUnavailable }
        if let expired = report.expiredOverrideID, profileDocument?.override?.id == expired {
            preferences.set(expired, forKey: H2TProfileDocument.expiredOverrideKey)
            readProfiles(from: preferences)
        }
        if running {
            let nextState = reconnecting ? "Восстанавливаю соединение…" :
                (!recoveryStatus.isEmpty ? recoveryStatus : (confirmed ? "Подключено" : "Проверяю подключение…"))
            if state != nextState { state = nextState }
        }
        if running {
            refreshPacketStatistics(received: report.received, sent: report.sent)
            if exitNodeID != report.exitID {
                exitNodeID = report.exitID
                if !controlInProgress && tunnelReady { refreshPublicIP(force: true) }
            }
        }
        if report.phase == "awaiting-registration" { showRegistration(report.registrationURL) }
        else if report.phase != "starting" && registrationURL != nil { registrationURL = nil }
        if !report.error.isEmpty { details = report.error }
        else if report.phase == "connected" {
            let label = report.fullTunnel ? "IPv4-трафик идёт через выбранный Exit Node." :
                ((current?.isEmpty == false) ? "Выбранные адреса идут через сеть. Остальной интернет идёт напрямую." :
                    "Приватная сеть подключена. Обычный интернет идёт напрямую.")
            if details != label { details = label }
        }
        else if report.phase == "starting", registrationURL == nil { details = "Подключаюсь к Headscale…" }
    }

    private func refreshPacketStatistics(received: Int64, sent: Int64) {
        let sample = ZTrafficSample(uptime: ProcessInfo.processInfo.systemUptime, rx: received, tx: sent)
        if rxBytes != received { rxBytes = received }
        if txBytes != sent { txBytes = sent }
        if let previous = lastStats, sample.uptime >= previous.uptime,
           sample.uptime - previous.uptime < 1, received >= previous.rx, sent >= previous.tx { return }
        defer { lastStats = sample }
        guard let previous = lastStats, let rate = sample.rate(since: previous) else {
            if downloadBytesPerSecond != 0 { downloadBytesPerSecond = 0 }
            if uploadBytesPerSecond != 0 { uploadBytesPerSecond = 0 }
            if !rateHistory.isEmpty { rateHistory = [] }
            return
        }
        if downloadBytesPerSecond != rate.download { downloadBytesPerSecond = rate.download }
        if uploadBytesPerSecond != rate.upload { uploadBytesPerSecond = rate.upload }
        rateHistory.append(H2TRateSample(timestamp: Date(),
            download: Double(rate.download), upload: Double(rate.upload)))
        if rateHistory.count > 40 { rateHistory.removeFirst(rateHistory.count - 40) }
    }

    func suspendMeasurements() {
        // An old response must not set the state or the speed after returning from sleep.
        runtimeRequest = nil
        statusID = nil
        runtimeConnected = false
        invalidateNetworkChecks()
        lastStats = nil
        downloadBytesPerSecond = 0
        uploadBytesPerSecond = 0
    }

    func refreshDevices() {
        guard !controlInProgress else { return }
        guard !retryingConnection || retryProgress.mayFetchDevices else { return }
        guard running, statusID == nil else { return }
        let requestID = UUID()
        statusID = requestID
        let server = configuredServerAddress
        send(action: "status", value: "") { [weak self] reply in
            guard let self, self.statusID == requestID else { return }
            self.statusID = nil
            guard self.running, self.configuredServerAddress == server else { return }
            if reply.ok, let snapshot = reply.snapshot, snapshot.ok {
                if !self.hasLoadedDevices { self.hasLoadedDevices = true }
                let next = snapshot.devices ?? []
                if self.devices != next {
                    let online: Set<String> = self.pingResults.isEmpty && self.pings.isEmpty && self.pingBusy.isEmpty
                        ? [] : ZPeerProbe.retainedIDs(from: self.devices, to: next)
                    if !self.pingResults.isEmpty {
                        let valid = self.pingResults.filter { online.contains($0.key) }
                        if valid != self.pingResults { self.pingResults = valid }
                    }
                    self.pings = self.pings.filter { online.contains($0.key) }
                    if !self.pingBusy.isSubset(of: online) { self.pingBusy.formIntersection(online) }
                    self.devices = next
                }
                if self.hostname != (snapshot.hostname ?? "") { self.hostname = snapshot.hostname ?? "" }
                if self.dnsDomains != (snapshot.dnsDomains ?? []) { self.dnsDomains = snapshot.dnsDomains ?? [] }
                if self.dnsServers != (snapshot.dnsServers ?? []) { self.dnsServers = snapshot.dnsServers ?? [] }
                if !self.managementError.isEmpty { self.managementError = "" }
            } else {
                self.pings.removeAll()
                self.pingBusy.removeAll()
                self.pingResults.removeAll()
                let message = reply.error ?? ""
                self.managementError = message.isEmpty ? "Не удалось получить список устройств." : message
                self.devices = []
            }
            if self.retryingConnection {
                self.retryProgress.receivedDevices = true
                if self.retryProgress.finished { self.finishRetry() }
            }
        }
    }

    func refreshPublicIP(force: Bool = false) {
        let interval: TimeInterval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 120 : 30
        guard !publicIPBusy, force || Date().timeIntervalSince(publicIPRequestedAt) >= interval else { return }
        publicIPRequestedAt = Date()
        publicIPBusy = true
        let requestedRoute = exitNodeID
        let requestedTunnelIP = connectedIP
        let epoch = recoveryEpoch
        let wasRunning = running
        func report(_ observation: String) {
            guard wasRunning, running, !epoch.isEmpty,
                  epoch == recoveryEpoch else { return }
            send(action: "healthObservation", value: observation,
                 fields: ["route": requestedRoute, "ip": requestedTunnelIP, "epoch": epoch]) { _ in }
        }
        publicIPTask = Task {
            defer {
                if !Task.isCancelled {
                    publicIPBusy = false
                    publicIPTask = nil
                }
            }
            do {
                let address = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.ipv4URL)
                guard !Task.isCancelled else { return }
                guard wasRunning == running, epoch == recoveryEpoch,
                      requestedRoute == exitNodeID, requestedTunnelIP == connectedIP else {
                    publicIPRequestedAt = .distantPast
                    return
                }
                publicIP = address
                report("ok")
                publicIPError = ""
                publicIPCheckedAt = Date()
            } catch {
                guard !Task.isCancelled else { return }
                guard wasRunning == running, epoch == recoveryEpoch,
                      requestedRoute == exitNodeID, requestedTunnelIP == connectedIP else {
                    publicIPRequestedAt = .distantPast
                    return
                }
                publicIP = ""
                publicIPError = error.localizedDescription
                report("failed")
            }
        }
    }

    func runConnectivityChecks() {
        guard !diagnosticsRunning else { return }
        diagnosticsRunning = true
        diagnosticResults = []
        let initialRoute = exitNodeID
        let initialIP = connectedIP
        let peer = devices.first { $0.exitNode && $0.online && !$0.selfDevice && !$0.dnsName.isEmpty }
            ?? devices.first { $0.online && !$0.selfDevice && !$0.dnsName.isEmpty }
        diagnosticResults.append(H2TDiagnosticResult(id: "Подключение VPN", passed: tunnelReady,
            detail: tunnelReady ? "Подключено · \(connectedIP)" : (active ? "Подключение пока не подтверждено." : "VPN отключён.")))
        diagnosticTask = Task {
            defer {
                if !Task.isCancelled {
                    diagnosticsRunning = false
                    diagnosticsCheckedAt = Date()
                    diagnosticTask = nil
                }
            }
            do {
                let ip = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.ipv4URL)
                guard !Task.isCancelled else { return }
                if initialRoute == exitNodeID && initialIP == connectedIP {
                    publicIP = ip
                    publicIPError = ""
                    publicIPCheckedAt = Date()
                }
                diagnosticResults.append(H2TDiagnosticResult(id: "Интернет · IPv4", passed: true, detail: "Публичный IP · \(ip)"))
            } catch {
                guard !Task.isCancelled else { return }
                diagnosticResults.append(H2TDiagnosticResult(id: "Интернет · IPv4", passed: false, detail: error.localizedDescription))
            }
            do {
                let ip = try await H2TConnectivityProbe.publicIP(at: H2TConnectivityProbe.namedURL)
                guard !Task.isCancelled else { return }
                diagnosticResults.append(H2TDiagnosticResult(id: "Публичный DNS", passed: true, detail: "Домен cloudflare.com доступен · \(ip)"))
            } catch {
                guard !Task.isCancelled else { return }
                diagnosticResults.append(H2TDiagnosticResult(id: "Публичный DNS", passed: false, detail: error.localizedDescription))
            }
            if let peer, running {
                do {
                    let addresses = try await H2TConnectivityProbe.resolve(peer.dnsName)
                    guard !Task.isCancelled else { return }
                    let matched = !Set(addresses).isDisjoint(with: Set(peer.ips))
                    diagnosticResults.append(H2TDiagnosticResult(id: "DNS Headscale", passed: matched,
                        detail: "\(peer.dnsName) → \(addresses.joined(separator: ", "))"))
                } catch {
                    guard !Task.isCancelled else { return }
                    diagnosticResults.append(H2TDiagnosticResult(id: "DNS Headscale", passed: false, detail: error.localizedDescription))
                }
                if let address = peer.ips.first(where: { $0.contains(".") }) ?? peer.ips.first {
                    let reply: H2TReply = await withCheckedContinuation { continuation in
                        send(action: "ping", value: address) { continuation.resume(returning: $0) }
                    }
                    guard !Task.isCancelled else { return }
                    let detail = reply.ping.map { peer.title + " · " + String(format: "%.1f мс", $0.latencyMS) + " · " + $0.path }
                        ?? reply.error ?? "Устройство не отвечает."
                    diagnosticResults.append(H2TDiagnosticResult(id: "Проверка отклика устройства", passed: reply.ok && reply.ping != nil, detail: detail))
                }
            } else {
                diagnosticResults.append(H2TDiagnosticResult(id: "DNS Headscale", passed: false, detail: "Подключитесь к VPN. Для проверки DNS нужно доступное устройство."))
                diagnosticResults.append(H2TDiagnosticResult(id: "Проверка отклика устройства", passed: false, detail: "Нет устройств в сети для проверки."))
            }
            if initialRoute != exitNodeID || initialIP != connectedIP {
                diagnosticResults.append(H2TDiagnosticResult(id: "Сеть изменилась", passed: false,
                    detail: "Маршрут изменился во время проверки. Запустите её для текущего соединения."))
            }
        }
    }

    func rename(to name: String, completion: @escaping (Bool) -> Void) {
        let newName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, !managementBusy else { completion(false); return }
        let server = configuredServerAddress
        managementBusy = true
        send(action: "rename", value: newName) { [weak self] reply in
            guard let self else { completion(false); return }
            self.managementBusy = false
            guard self.running, self.configuredServerAddress == server else { completion(false); return }
            self.managementError = reply.error ?? ""
            if reply.ok {
                self.hostname = newName
                self.statusID = nil
                self.refreshDevices()
            }
            completion(reply.ok)
        }
    }

    private func readProfiles(from defaults: UserDefaults) {
        do {
            let document = try H2TProfileDocument.load(from: defaults)
            if document.revision != profileDocument?.revision || document.override != profileDocument?.override {
                profileDocument = document
            }
        } catch {
            profileDocument = nil
            profileError = error.localizedDescription
        }
    }

    private func editProfiles(_ edit: (inout H2TProfileDocument) throws -> Void) -> Bool {
        guard !busy, !controlInProgress, !active || running else {
            profileError = "Дождитесь подключения VPN, чтобы изменить профиль."
            return false
        }
        do {
            var document = try H2TProfileDocument.load(from: preferences)
            try edit(&document)
            try document.save(to: preferences)
            profileDocument = document
            profileError = ""
            preferencesChanged = true
            flushPreferences()
            return true
        } catch {
            profileError = error.localizedDescription
            return false
        }
    }

    @discardableResult func saveNetworkProfile(_ profile: H2TNetworkProfile, original: H2TNetworkProfile?) -> Bool {
        editProfiles { document in
            if let original {
                guard let index = document.profiles.firstIndex(where: { $0.id == original.id }),
                      document.profiles[index] == original else {
                    throw H2TProfileUIError("Профиль изменился. Откройте его снова, чтобы увидеть актуальные настройки.")
                }
                document.profiles[index] = profile
            } else {
                document.profiles.append(profile)
            }
        }
    }

    @discardableResult func deleteNetworkProfile(_ profile: H2TNetworkProfile) -> Bool {
        editProfiles { document in
            guard profile.match != .fallback, document.profiles.contains(profile) else {
                throw H2TProfileUIError("Этот профиль нельзя удалить.")
            }
            document.profiles.removeAll { $0.id == profile.id }
        }
    }

    @discardableResult func applyNetworkProfile(id: String, temporarily: Bool = false) -> Bool {
        editProfiles { document in
            guard let profile = document.profiles.first(where: { $0.id == id }) else {
                throw H2TProfileUIError("Выбранный профиль недоступен.")
            }
            var selection = try override(for: profile.route, temporary: temporarily)
            selection.profileName = profile.name
            selection.profileID = profile.id
            document.override = selection
        }
    }

    @discardableResult func overrideRoute(_ route: H2TProfileRoute, temporarily: Bool) -> Bool {
        editProfiles { $0.override = try override(for: route, temporary: temporarily) }
    }

    private func override(for route: H2TProfileRoute, temporary: Bool) throws -> H2TRouteOverride {
        if temporary {
            guard running, !profileNetwork.isEmpty else {
                throw H2TProfileUIError("Дождитесь, пока приложение определит текущую сеть.")
            }
            return H2TRouteOverride(route: route, networkKey: profileNetwork)
        }
        return H2TRouteOverride(route: route, networkKey: nil)
    }

    func changeCurrentDNS(useNetwork: Bool) {
        guard running, !profileNetwork.isEmpty, exitNodeID.isEmpty else { return }
        let network = currentNetwork
        _ = editProfiles { document in
            try document.setNetworkDNS(useNetwork, for: network)
        }
    }

    @discardableResult func resumeNetworkProfiles() -> Bool {
        editProfiles { $0.override = nil }
    }

    func setLocalJITEnabled(_ enabled: Bool) {
        guard !busy, !controlInProgress, !active || running else {
            profileError = "Дождитесь подключения VPN."
            return
        }
        localJITEnabled = enabled
        preferences.set(enabled, forKey: "localJITEnabled")
        preferencesChanged = true
        flushPreferences()
    }

    func checkHealthNow() {
        guard running else { return }
        send(action: "checkHealth", value: "") { [weak self] reply in
            if !reply.ok { self?.managementError = reply.error ?? "Не удалось начать проверку." }
        }
    }

    func repairConnection() {
        guard running else { return }
        send(action: "repair", value: "") { [weak self] reply in
            if !reply.ok { self?.managementError = reply.error ?? "Не удалось запустить восстановление" }
        }
    }

    private func flushPreferences() {
        guard preferencesChanged, !syncingPreferences, !updatingOnDemand, !busy,
              let manager, let server = configuredServerAddress,
              let previous = manager.protocolConfiguration as? NETunnelProviderProtocol,
              let protocolCopy = previous.copy() as? NETunnelProviderProtocol else { return }
        preferencesChanged = false
        let payload: Data
        do {
            payload = try H2TVPNPreferences(from: preferences).encode()
        } catch {
            profileError = error.localizedDescription
            return
        }
        let alreadySaved = previous.providerConfiguration?[H2TVPNPreferences.configurationKey] as? Data == payload
        if alreadySaved && pendingDelivery != server { return }
        var configuration = protocolCopy.providerConfiguration ?? [:]
        configuration[H2TVPNPreferences.configurationKey] = payload
        protocolCopy.providerConfiguration = configuration
        manager.protocolConfiguration = protocolCopy
        syncingPreferences = true
        Task { @MainActor in
            do {
                if !alreadySaved { try await manager.saveToPreferences() }
                if running, configuredServerAddress == server {
                    let reply: H2TReply = await withCheckedContinuation { continuation in
                        send(action: H2TVPNPreferences.messageAction, value: payload.base64EncodedString(),
                             fields: ["server": server]) { continuation.resume(returning: $0) }
                    }
                    if !reply.ok {
                        pendingDelivery = server
                        pendingError = reply.error ?? "Настройки сохранены. Переподключитесь, чтобы их применить."
                        profileError = pendingError
                        if gatewayPhase == .applying { gatewayPhase = .failed }
                    } else {
                        if profileError == pendingError { profileError = "" }
                        pendingError = ""
                        pendingDelivery = nil
                        refreshExtensionStatus()
                        refreshDevices()
                    }
                }
            } catch {
                manager.protocolConfiguration = previous
                profileError = "Не удалось обновить профиль VPN: " + error.localizedDescription
                if gatewayPhase == .applying { gatewayPhase = .failed }
            }
            syncingPreferences = false
            flushPreferences()
            if running, !connectionPaused, !busy { enableOnDemand(manager) }
        }
    }

    var wifiGatewaySettings: [String: Any]? { preferences.dictionary(forKey: "wifiGatewaySettings") }

    #if os(iOS)
    // The host can briefly have the old VPN manager while a different server's
    // preferences are active. Never show or submit a draft across that boundary.
    var routeSettingsServer: String? {
        guard let address = configuredServerAddress,
              preferences.string(forKey: "activeHeadscaleSettingsAddress") == address else { return nil }
        return address
    }

    // Status updates redraw the dashboard frequently. Decode the list catalog
    // only when the stored value changes, including when switching servers.
    private var routeCatalogCache: (server: String, data: Data, lists: [H2TSiteList])?
    private var routeCatalog: [H2TSiteList]? {
        guard let server = routeSettingsServer, let data = preferences.data(forKey: H2TRouteCatalog.key) else {
            routeCatalogCache = nil
            return nil
        }
        if let cache = routeCatalogCache, cache.server == server, cache.data == data { return cache.lists }
        guard let rows = try? PropertyListDecoder().decode([H2TSiteList].self, from: data) else { return nil }
        routeCatalogCache = (server, data, rows)
        return rows
    }

    var selectedRoutes: H2TSelectedRoutes {
        guard let server = routeSettingsServer, running, !profileNetwork.isEmpty,
              let document = profileDocument, appliedProfileRevision == document.revision.uuidString,
              let owner = devices.first(where: { $0.selfDevice && !$0.id.isEmpty }) else {
            return H2TSelectedRoutes(wifiGatewaySettings, catalog: routeCatalog)
        }
        let scope = document.routeSourceKey(server: server, network: currentNetwork)
        return H2TSelectedRoutes(wifiGatewaySettings, scope: scope, ownerID: owner.id,
                                 catalog: routeCatalog)
    }

    var routePreferenceSummary: String {
        guard routeSettingsServer != nil else { return "" }
        let routes = selectedRoutes
        if !profileError.isEmpty { return "Проверьте" }
        if !routes.receives && !routes.sharePublic {
            if routes.scope == nil && wifiGatewaySettings?["routeSources"] != nil {
                return running ? "Проверка…" : "Сохранено"
            }
            return "Выкл."
        }
        if !running { return "Сохранено" }
        if !tunnelReady || gatewayPhase == .applying { return "Проверка…" }
        if gatewayPhase == .invalid || gatewayPhase == .failed { return "Проверьте" }
        return routes.summary
    }

    func fetchLists(peer: String, server: String) async throws -> [H2TSourceList] {
        let data = try await taildropMessage(["action":"siteCatalog", "value":peer], server: server, ip: connectedIP)
        let response = try JSONDecoder().decode(H2TSourceReply.self, from: data)
        guard response.ok else { throw H2TCatalogError(response.error ?? "Источник недоступен.") }
        return response.siteCatalog ?? []
    }

    func saveSelectedRoutes(_ request: H2TSelectedRoutes, replacing original: H2TSelectedRoutes,
                            server: String) -> String {
        guard !busy, !savingAutoConnect, !retryingConnection,
              !running || gatewayPhase != .applying else { return "Дождитесь применения настроек VPN." }
        guard routeSettingsServer == server, selectedRoutes == original, request.scope == original.scope,
              request.ownerID == original.ownerID else {
            return "Профиль или маршруты изменились. Откройте настройки заново."
        }
        do {
            let checked = try request.checked()
            // Merge only route choices. Preserve LAN/Exit, other profiles and widget changes.
            var values = wifiGatewaySettings ?? [:]
            values["acceptRoutes"] = checked.legacyAll
            if !checked.legacyAll {
                values["acceptLAN"] = checked.acceptLAN
                if let scope = checked.scope {
                    var entries = values["routeSources"] as? [String: [String: [String]]] ?? [:]
                    if checked.acceptExternal {
                        let available = Set(devices.filter { !$0.selfDevice }.map(\.id)).union(original.sourceIDs)
                        guard checked.sourceIDs.isSubset(of: available),
                              Set(checked.standby.values).isSubset(of: available.union(original.standby.values)) else {
                            return "Источник недоступен. Обновите список устройств."
                        }
                    }
                    if checked.acceptExternal || !checked.readers.isEmpty {
                        var entry = ["owner": [checked.ownerID], "readers": checked.readers.sorted()]
                        if checked.acceptExternal {
                            entry["peers"] = checked.sourceIDs.sorted()
                            if checked.externalPaused { entry["paused"] = ["1"] }
                            if let pin = checked.listPin { entry["widgetList"] = pin.stored }
                            for (id, keys) in checked.selectedLists { entry["lists." + id] = keys }
                            for (id, reserve) in checked.standby { entry["standby." + id] = [reserve] }
                        }
                        entries[scope] = entry
                    } else { entries.removeValue(forKey: scope) }
                    if entries.isEmpty { values.removeValue(forKey: "routeSources") }
                    else { values["routeSources"] = entries }
                }
            }
            values["sharePublic"] = checked.sharePublic
            values["publicRoutes"] = checked.projection
            var exported = [String: [String]]()
            if checked.sharePublic {
                for list in checked.lists where list.selected { exported[list.name] = list.entries.filter { !$0.contains(":") } }
            }
            values["siteLists"] = exported
            let data = try PropertyListEncoder().encode(checked.lists)
            let result = saveGateway(values)
            if result.isEmpty { preferences.set(data, forKey: H2TRouteCatalog.key) }
            return result
        } catch { return error.localizedDescription }
    }
    #endif

    func saveLocalSharing(enabled: Bool, network: H2TLocalNetwork?, subnet: String) -> String {
        var values = wifiGatewaySettings ?? [:]
        let old = H2TVPNPreferences.WiFiGateway(values)
        if enabled {
            guard let network, network.canShare, localNetworks.contains(network),
                  let normalized = H2TWiFiRoutes.normalized(subnet, within: network.subnet) else {
                return "Сеть изменилась. Выберите подключение и проверьте границы подсетей."
            }
            values["kind"] = network.kind
            values["interface"] = network.interface
            values["ssid"] = network.ssid
            values["binding"] = network.binding
            values["localSubnet"] = network.subnet
            values["subnet"] = normalized
        }
        values["enabled"] = enabled
        if old.independentExit != true && (!enabled || old.selectedNetwork(in: localNetworks) != network) {
            values["exit"] = false
        }
        if enabled && H2TVPNPreferences.WiFiGateway(values).selectedNetwork(in: localNetworks) == nil {
            return "Одинаковые диапазоны на разных адаптерах. Выберите однозначную сеть."
        }
        return saveGateway(values)
    }

    // Pausing withdraws only the default routes. Subnet selection stays intact.
    // A legacy network-bound exit cannot be resumed on an arbitrary network.
    var exitPaused: Bool {
        wifiGatewaySettings?["exitPausedAt"] is Date && wifiGatewaySettings?["exit"] as? Bool != true
    }

    var canPauseExit: Bool {
        offersExit && wifiGatewaySettings?["independentExit"] as? Bool == true
    }

    func pauseSharingExit(fromControl: Bool = false) -> String {
        guard canPauseExit, let values = ZHSControlCommand.pause.gatewayChange(wifiGatewaySettings)
            else { return "Раздача уже изменилась." }
        return saveGateway(values, fromControl: fromControl)
    }

    func setSharingExit(_ enabled: Bool, fromControl: Bool = false) -> String {
        if enabled && (!exitNodeID.isEmpty || chosenRoute.exitID != nil) {
            return "Выберите «Напрямую», затем включите раздачу интернета."
        }
        let action: ZHSControlCommand = enabled ? (exitPaused ? .resume : .start) : .stop
        guard let values = action.gatewayChange(wifiGatewaySettings) else { return "Раздача уже изменилась." }
        return saveGateway(values, fromControl: fromControl)
    }

    private func saveGateway(_ values: [String: Any], fromControl: Bool = false) -> String {
        guard (!controlInProgress || fromControl), !busy, !active || (running && !providerUnavailable && !retryingConnection) else {
            return "Дождитесь подключения VPN."
        }
        profileError = ""
        objectWillChange.send()
        preferences.set(values, forKey: "wifiGatewaySettings")
        if running { installedExternal = nil; gatewayPhase = .applying; wifiGatewayStatus = "Проверяю маршруты…" }
        preferencesChanged = true
        flushPreferences()
        return ""
    }

    private func finishRetry() {
        guard retryingConnection else { return }
        retryID = nil
        retryingConnection = false
    }

    func retryConnection() {
        guard !busy, !retryingConnection else { return }
        guard !savingAutoConnect else {
            managementError = "Идёт сохранение профиля. Повторите проверку через несколько секунд."
            return
        }
        let id = UUID()
        retryID = id
        retryProgress = H2TRetryProgress()
        retryingConnection = true
        statusID = nil
        runtimeRequest = nil
        managementError = ""
        let server = configuredServerAddress
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 9_000_000_000)
            guard retryID == id else { return }
            providerUnavailable = running
            managementError = "Не удалось получить состояние VPN. Переподключите VPN."
            finishRetry()
        }
        Task { @MainActor in
            do {
                let profiles = try await NETunnelProviderManager.loadAllFromPreferences()
                guard retryID == id else { return }
                guard let selected = preferredProfile(profiles, server: server) else {
                    throw H2TProfileUIError("Профиль VPN не найден. Откройте настройки сервера.")
                }
                manager = selected
                loadHostPreferences()
                onDemandEnabled = selected.isOnDemandEnabled
                preferLocalChannel = true
                updateConnectionState(restoreOnDemand: false)
                guard running else { finishRetry(); return }
                retryProgress.loadedProfile = true
                runtimeRequest = nil
                statusID = nil
                refreshExtensionStatus()
                refreshDevices()
                flushPreferences()
            } catch {
                guard retryID == id else { return }
                managementError = "Не удалось перечитать профиль VPN. " + error.localizedDescription
                finishRetry()
            }
        }
    }

    func reconnectProfile() {
        guard running, !busy, !retryingConnection,
              let server = configuredServerAddress,
              let config = manager?.protocolConfiguration as? NETunnelProviderProtocol else { return }
        let saved = config.providerConfiguration?["hostname"] as? String ?? ""
        let name = hostname.isEmpty ? (saved.isEmpty ? UIDevice.current.name : saved) : hostname
        connect(controlURL: server, hostname: name)
    }

    func ping(_ device: H2TDevice) {
        guard running, device.online, !device.selfDevice, !pingBusy.contains(device.id),
              let ip = device.pingAddress else { return }
        let token = UUID()
        pings[device.id] = token
        pingBusy.insert(device.id)
        pingResults[device.id] = "Проверяю…"
        send(action: "ping", value: ip) { [weak self] reply in
            guard let self, self.pings[device.id] == token else { return }
            self.pings[device.id] = nil
            self.pingBusy.remove(device.id)
            guard self.running && self.devices.contains(where: {
                $0.id == device.id && $0.online && $0.ips.contains(ip)
            }) else { self.pingResults[device.id] = nil; return }
            if let ping = reply.ping, reply.ok {
                let route = ping.path == "DERP" ? "DERP " + (ping.derp ?? "") : ping.path
                self.pingResults[device.id] = String(format: "%.1f мс · %@", ping.latencyMS, route)
            } else {
                self.pingResults[device.id] = reply.error ?? "Пинг не прошёл"
            }
        }
    }

    func formattedBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 Б" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary)
    }

    private func send(action: String, value: String, fields: [String: String] = [:], completion: @escaping (H2TReply) -> Void) {
        let payload = fields.merging(["action": action, "value": value]) { _, command in command }
        sendMessage(payload) { result in
            switch result {
            case .success(let response):
                let reply = try? JSONDecoder().decode(H2TReply.self, from: response)
                completion(reply ?? H2TReply(ok: false, error: "Расширение VPN вернуло некорректный ответ", snapshot: nil, ping: nil))
            case .failure(let error):
                completion(H2TReply(ok: false, error: error.localizedDescription, snapshot: nil, ping: nil))
            }
        }
    }

    #if os(iOS)
    // Recheck the live VPN map before any scheduled panel read. A cached IP
    // alone does not establish that the address still belongs to this router.
    func validateRouter(_ endpoint: ZRouterEndpoint) async throws {
        let epoch = recoveryEpoch
        guard running, !providerUnavailable, !epoch.isEmpty, !controlInProgress,
              manager?.connection.status == .connected,
              endpoint.matches(devices, server: configuredServerAddress, owner: connectedIP) else { throw ZKeenError.changed }
        let reply: H2TReply = await withCheckedContinuation { result in
            send(action: "status", value: "") { result.resume(returning: $0) }
        }
        try Task.checkCancellation()
        guard running, recoveryEpoch == epoch, manager?.connection.status == .connected,
              reply.ok, let snapshot = reply.snapshot, snapshot.ok,
              endpoint.matches(snapshot.devices ?? [], server: configuredServerAddress, owner: connectedIP)
        else { throw ZKeenError.changed }
    }
    #endif

    // Bind every chunk to the same Headscale network and local node. The
    // paired channel works even when the signing profile lacks App Groups.
    func taildropMessage(_ fields: [String: String], server: String, ip: String) async throws -> Data {
        let epoch = recoveryEpoch
        let catalog = fields["action"] == "siteCatalog"
        let changed = H2TProfileUIError(catalog ? "Соединение изменилось. Обновите списки." : "Соединение изменилось. Откройте передачу файлов заново.")
        guard running, !providerUnavailable, !server.isEmpty, !ip.isEmpty,
              configuredServerAddress == server, connectedIP == ip,
              let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { throw changed }
        var payload = fields
        payload["server"] = server
        payload["ip"] = ip
        let result: Data = try await withCheckedThrowingContinuation { continuation in
            sendMessage(payload) { continuation.resume(with: $0) }
        }
        guard manager?.connection === session, session.status == .connected, running,
              !catalog || epoch == recoveryEpoch,
              configuredServerAddress == server, connectedIP == ip else { throw changed }
        return result
    }

    private func sendMessage(_ payload: [String: String], completion: @escaping (Result<Data, Error>) -> Void) {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            completion(.failure(H2TProfileUIError("VPN отключён.")))
            return
        }
        guard let request = try? JSONSerialization.data(withJSONObject: payload) else {
            completion(.failure(H2TProfileUIError("Не удалось сформировать запрос.")))
            return
        }
        let config = manager?.protocolConfiguration as? NETunnelProviderProtocol
        let pairing = config?.providerConfiguration?[H2TControlChannel.configurationKey] as? Data
        let action = payload["action"] ?? ""
        let readOnly = action == H2TVPNRuntime.messageAction || action == "status" || action == "siteCatalog"
        let deadline: UInt64 = readOnly && action != "siteCatalog" ? 2 : 12
        let missing = H2TProfileUIError("Нет ответа от VPN-расширения.")
        var completed = false
        var triedLocal = false
        var awaitingLocal = false
        var triedSystem = false
        var timer: Task<Void, Never>?
        func finish(_ result: Result<Data, Error>) {
            guard !completed else { return }
            completed = true
            timer?.cancel()
            timer = nil
            completion(result)
        }
        func local() {
            guard !completed else { return }
            guard !triedLocal, let pairing, pairing.count == 32, running else {
                if !triedSystem { systemMessage() } else { finish(.failure(missing)) }
                return
            }
            triedLocal = true
            awaitingLocal = true
            H2TControlChannel.request(request, secret: pairing, timeout: Double(deadline)) { outcome in
                Task { @MainActor in
                    guard !completed else { return }
                    awaitingLocal = false
                    switch outcome {
                    case .reply(let bytes):
                        if self.manager?.connection === session { self.preferLocalChannel = true }
                        finish(.success(bytes))
                    case .unavailable:
                        if !triedSystem { systemMessage() } else { finish(.failure(missing)) }
                    case .unconfirmed:
                        if readOnly && !triedSystem { systemMessage() }
                        else { finish(.failure(missing)) }
                    }
                }
            }
        }
        func systemMessage() {
            guard !completed, !triedSystem else { return }
            triedSystem = true
            timer = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: deadline * 1_000_000_000)
                    if readOnly && !triedLocal { local() }
                    else { finish(.failure(missing)) }
                } catch {}
            }
            do {
                try session.sendProviderMessage(request) { response in
                    Task { @MainActor in
                        guard !completed else { return }
                        timer?.cancel()
                        if let response, !response.isEmpty {
                            if self.manager?.connection === session { self.preferLocalChannel = false }
                            finish(.success(response))
                        } else if readOnly && !triedLocal { local() }
                        else if !awaitingLocal { finish(.failure(missing)) }
                    }
                }
            } catch {
                timer?.cancel()
                if !triedLocal { local() } else { finish(.failure(error)) }
            }
        }
        if preferLocalChannel || !readOnly { local() } else { systemMessage() }
    }

    private func failure(_ label: String, _ error: Error) {
        details = "\(label): \(error.localizedDescription)"
        busy = false
        updateConnectionState()
    }
}


// LiveActivityIntent runs in the app process, including a cold background launch.
// Never infer VPN state from the widget cache or switch servers for a button.
extension H2TVPNController {
    private static let controlWait = ZHSControlError("VPN уже меняет настройки. Дождитесь завершения.")
    private static let controlStale = ZHSControlError("Состояние изменилось. Обновите виджет и повторите действие.")
    private static let controlTimeout = ZHSControlError("Расширение не подтвердило действие. Обновите статус VPN.")

    func runWidgetCommand(_ command: ZHSControlCommand) async throws {
        guard UIApplication.shared.isProtectedDataAvailable else {
            throw ZHSControlError("Разблокируйте устройство для управления VPN.")
        }
        guard !savingAutoConnect, !busy, !retryingConnection, !managementBusy else { throw Self.controlWait }
        controlInProgress = true
        profileRead = UUID()
        runtimeRequest = nil
        statusID = nil
        defer {
            controlInProgress = false
            if manager == nil { reloadProfile() }
            else if UIApplication.shared.applicationState == .active {
                refreshExtensionStatus()
                refreshDevices()
            }
        }

        let desired = configuredServerAddress ??
            preferences.string(forKey: "activeHeadscaleSettingsAddress").flatMap(H2TServerAddress.normalize) ??
            preferences.string(forKey: "headscaleControlURL").flatMap(H2TServerAddress.normalize)
        let profiles = try await NETunnelProviderManager.loadAllFromPreferences()
        try Task.checkCancellation()
        guard !busy, !updatingOnDemand, !syncingPreferences, !retryingConnection else { throw Self.controlWait }
        let matching = profiles.filter {
            guard let proto = $0.protocolConfiguration as? NETunnelProviderProtocol,
                  proto.providerBundleIdentifier == H2TConfig.extensionID else { return false }
            return true
        }
        guard matching.count == 1, let profile = preferredProfile(matching, server: desired),
              let proto = profile.protocolConfiguration as? NETunnelProviderProtocol,
              let raw = proto.providerConfiguration?["controlURL"] as? String,
              let server = H2TServerAddress.normalize(raw) else {
            throw ZHSControlError("Откройте ZHeadscale и выберите сохранённый профиль VPN.")
        }
        manager = profile
        loadHostPreferences()
        onDemandEnabled = profile.isOnDemandEnabled
        updateConnectionState(restoreOnDemand: false)
        let limit = ContinuousClock.now.advanced(by: .seconds(12))
        if command == .disconnect {
            if profile.connection.status != .disconnected || profile.isOnDemandEnabled {
                let ok: Bool = await withCheckedContinuation { result in
                    disconnect(fromControl: true) { result.resume(returning: $0) }
                }
                guard ok, manager === profile else { throw Self.controlTimeout }
            }
            guard profile.connection.status == .disconnected || profile.connection.status == .invalid else {
                throw Self.controlTimeout
            }
            await showControlResult(.offline, startActivity: false)
            return
        }
        if profile.connection.status == .disconnected {
            if command == .refresh {
                await showControlResult(.offline, startActivity: false)
                return
            }
            guard command == .connect, profile.isEnabled, !preferencesChanged else {
                throw ZHSControlError("Откройте ZHeadscale и подключите сохранённый профиль VPN.")
            }
            // Use the existing configuration, pairing and node registration.
            // No profile creation, new key or interactive login from a widget.
            try profile.connection.startVPNTunnel()
            connectionPaused = false
            preferences.set(false, forKey: "connectionPaused")
        }
        if command == .connect {
            while profile.connection.status != .connected {
                guard manager === profile, configuredServerAddress == server,
                      profile.connection.status != .invalid, profile.connection.status != .disconnecting,
                      ContinuousClock.now < limit else {
                    throw ZHSControlError("VPN пока не подключён. Если требуется вход, откройте ZHeadscale.")
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        guard profile.connection.status == .connected else { throw Self.controlWait }
        updateConnectionState(restoreOnDemand: false)
        let report = try await controlReport(profile, server: server)
        let current = controlSnapshot(report)
        if command == .connect || command == .refresh {
            if command == .connect && connectionPaused {
                connectionPaused = false
                preferences.set(false, forKey: "connectionPaused")
            }
            await showControlResult(current, startActivity: current.servingExit)
            if command == .connect, autoConnectPreferred, !profile.isOnDemandEnabled, !connectionPaused {
                enableOnDemand(profile, fromControl: true)
                while updatingOnDemand && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(80)) }
            }
            return
        }
        guard report.gatewaySettled == true, profileDocument != nil, !preferencesChanged,
              pendingDelivery == nil, !syncingPreferences, !busy, !updatingOnDemand else { throw Self.controlWait }
        let remote = chosenRoute.exitID != nil || report.fullTunnel || routeSettling
        switch command.decision(current, requested: exitRequested, remote: remote) {
        case .unavailable:
            await showControlResult(current, startActivity: false)
            throw Self.controlStale
        case .satisfied:
            await showControlResult(current, startActivity: current.servingExit)
            return
        case .apply: break
        }
        try Task.checkCancellation()
        let oldGateway = wifiGatewaySettings
        let error: String
        switch command {
        case .routesPause, .routesResume, .listPause, .listResume:
            guard let oldGateway, let scope = report.routeScope, !report.profileNetwork.isEmpty,
                  report.gatewayPhase != .invalid, report.gatewayPhase != .failed,
                  report.installedExternal != nil, !report.recoveryEpoch.isEmpty,
                  let document = profileDocument, report.appliedRevision == document.revision.uuidString,
                  routeSettingsServer == server, scope == document.routeSourceKey(server: server, network: currentNetwork),
                  let cached = ZHSWidgetStore.read(), cached.valid(at: Date()), cached.externalRoutes == current.externalRoutes
            else { throw Self.controlStale }
            let next: [String: Any]?
            if command.changesList {
                guard let token = current.listToken, cached.listToken == token, cached.listEnabled == current.listEnabled
                else { throw Self.controlStale }
                next = H2TVPNPreferences.WiFiGateway.changingList(oldGateway, scope: scope, token: token,
                                                                  enabled: command == .listResume)
            } else {
                next = H2TVPNPreferences.WiFiGateway.changingReception(oldGateway, scope: scope,
                                                                       enabled: command == .routesResume)
            }
            guard let next else { throw Self.controlStale }
            error = saveGateway(next, fromControl: true)
        case .start, .resume: error = setSharingExit(true, fromControl: true)
        case .pause: error = pauseSharingExit(fromControl: true)
        case .stop: error = setSharingExit(false, fromControl: true)
        default: throw Self.controlStale
        }
        guard error.isEmpty else { throw ZHSControlError(error) }
        let pauseDate = wifiGatewaySettings?["exitPausedAt"] as? Date
        // Saving preferences and applying a gateway in the Go bridge are
        // distinct stages. A timeout never sends a second write.
        while syncingPreferences {
            guard ContinuousClock.now < limit else { throw Self.controlTimeout }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard pendingDelivery == nil else { throw Self.controlTimeout }
        if !profileError.isEmpty {
            // saveToPreferences failed before delivery. Restore only this edit.
            if manager === profile, configuredServerAddress == server {
                if let oldGateway { preferences.set(oldGateway, forKey: "wifiGatewaySettings") }
                else { preferences.removeObject(forKey: "wifiGatewaySettings") }
            }
            throw Self.controlTimeout
        }
        while ContinuousClock.now < limit {
            let after = try await controlReport(profile, server: server)
            guard after.ip == report.ip, after.recoveryEpoch == report.recoveryEpoch else { throw Self.controlStale }
            if command.changesRoutes {
                guard after.profileNetwork == report.profileNetwork, after.appliedRevision == report.appliedRevision,
                      !after.fullTunnel, after.exitID.isEmpty else { throw Self.controlStale }
                if let scope = after.routeScope, scope != report.routeScope { throw Self.controlStale }
            }
            if command.changesList, let token = after.listToken, token != report.listToken { throw Self.controlStale }
            if command.confirmed(controlSnapshot(after), pauseDate: pauseDate, settled: after.gatewaySettled == true,
                                 listToken: report.listToken) {
                await showControlResult(controlSnapshot(after), startActivity: command == .start || command == .resume)
                return
            }
            if after.gatewayPhase == .failed || after.gatewayPhase == .invalid { break }
            try await Task.sleep(for: .milliseconds(180))
        }
        throw Self.controlTimeout
    }

    private func controlReport(_ profile: NETunnelProviderManager, server: String) async throws -> H2TVPNRuntime {
        try Task.checkCancellation()
        guard manager === profile, configuredServerAddress == server,
              profile.connection.status == .connected else { throw Self.controlStale }
        let bytes: Data = try await withCheckedThrowingContinuation { result in
            sendMessage(["action": H2TVPNRuntime.messageAction, "server": server]) { result.resume(with: $0) }
        }
        try Task.checkCancellation()
        guard manager === profile, configuredServerAddress == server, profile.connection.status == .connected,
              let report = try? JSONDecoder().decode(H2TVPNRuntime.self, from: bytes),
              report.server == server, report.phase == "connected", !report.ip.isEmpty else { throw Self.controlStale }
        runtimeFailures = 0
        providerUnavailable = false
        lastProviderReply = ProcessInfo.processInfo.systemUptime
        updateRuntime(report)
        return report
    }

    private func controlSnapshot(_ report: H2TVPNRuntime) -> ZHSWidgetSnapshot {
        let since = report.exitStartedAt ?? manager?.connection.connectedDate
        return .make(connected: true, phase: report.gatewayPhase?.rawValue ?? "waiting",
                     exitID: report.exitID, subnets: report.advertisedSubnet ?? "", since: since,
                     pausedAt: report.exitPausedAt, independent: wifiGatewaySettings?["independentExit"] as? Bool == true,
                     warning: report.networkWarning == true, routeCount: report.installedExternal?.count ?? 0,
                     externalRoutes: !report.fullTunnel && report.gatewaySettled == true &&
                        report.installedExternal != nil ? report.externalRoutes : nil,
                     listToken: report.listToken, listEnabled: report.listEnabled)
    }

    private func showControlResult(_ snapshot: ZHSWidgetSnapshot, startActivity: Bool) async {
        ZHSWidgetStore.publish(snapshot)
        await ZHSActivityController.shared.syncAfterControl(snapshot, mayStart: startActivity)
    }
}

#endif

enum H2TStyle {
    #if os(iOS)
    static let accent = adaptive(light: 0x1558CF, dark: 0x71B5FF, strongLight: 0x003794, strongDark: 0xA4D5FF)
    static let indigo = adaptive(light: 0x5742C4, dark: 0xB0A1FF, strongLight: 0x37268C, strongDark: 0xD5CBFF)

    private static func adaptive(light: UInt32, dark: UInt32, strongLight: UInt32, strongDark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let high = traits.accessibilityContrast == .high
            let hex = traits.userInterfaceStyle == .dark ? (high ? strongDark : dark) : (high ? strongLight : light)
            return UIColor(red: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }
    #else
    static let accent = Color(red: 0.32, green: 0.88, blue: 0.78)
    static let mint = accent
    static let indigo = Color(red: 0.63, green: 0.55, blue: 0.99)
    #endif
}

// Small reusable surfaces, built with native SwiftUI and SF Symbols.
// The throughput graph uses Apple's Swift Charts (iOS 16+).
struct H2TTrafficChart: View {
    let samples: [H2TRateSample]

    @ViewBuilder private var legend: some View {
        Label("Приём", systemImage: "arrow.down.circle.fill").foregroundStyle(H2TStyle.accent)
        Label("Отправка", systemImage: "arrow.up.circle.fill").foregroundStyle(H2TStyle.indigo)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Скорость передачи").font(.headline)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { legend }.fixedSize()
                VStack(alignment: .leading, spacing: 8) { legend }
            }
            .font(.subheadline)
            if samples.count < 2 || !samples.contains(where: { $0.download > 0 || $0.upload > 0 }) {
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path")
                        .foregroundStyle(.secondary)
                    Text("Ожидаю трафик VPN")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            } else if #available(iOS 16, macOS 13, *) {
                Chart {
                    ForEach(samples) { sample in
                        LineMark(x: .value("Время", sample.timestamp),
                                 y: .value("Приём", sample.download),
                                 series: .value("Направление", "Приём"))
                            .foregroundStyle(H2TStyle.accent)
                            .interpolationMethod(.linear)
                        LineMark(x: .value("Время", sample.timestamp),
                                 y: .value("Отправка", sample.upload),
                                 series: .value("Направление", "Отправка"))
                            .foregroundStyle(H2TStyle.indigo)
                            .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 3]))
                            .interpolationMethod(.linear)
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisGridLine()
                        AxisValueLabel()
                    }
                }
                .chartYAxisLabel("Б/с")
                .chartXAxis(.hidden)
                .frame(height: 108)
                .accessibilityLabel("Текущая скорость приёма и отправки")
            } else {
                Text("Текущая скорость показана выше.").foregroundStyle(.secondary)
            }
        }
        .padding(16)
    }
}

private struct ContentUnavailableViewPlaceholder: View {
    var body: some View {
        HStack(spacing: 9) {
            ProgressView()
            Text("Измеряю скорость…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 98)
    }
}

struct H2TDeviceRow: View {
    @EnvironmentObject var admin: H2TAdminStore
    let device: H2TDevice
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: device.symbol)
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .background(H2TStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                .foregroundStyle(H2TStyle.accent)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(admin.node(for: device.ips)?.title ?? device.title).font(.body.weight(.semibold))
                    if device.selfDevice { Text("ЭТО УСТРОЙСТВО").font(.system(size: 9, weight: .heavy)).foregroundStyle(H2TStyle.accent) }
                }
                Text(device.address).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            if device.exitNodeOption {
                Image(systemName: "globe.europe.africa.fill")
                    .foregroundStyle(H2TStyle.indigo)
                    .accessibilityLabel("Доступен как Exit Node")
            }
            Label(device.online ? "В сети" : "Не в сети",
                  systemImage: device.online ? "circle.fill" : "circle")
                .font(.caption2.weight(.medium))
                .foregroundStyle(device.online ? H2TStyle.accent : .secondary)
                .labelStyle(.titleAndIcon)
        }
        .padding(.vertical, 5)
    }
}

#if os(macOS)
struct H2THomeView: View {
    @ObservedObject var vpn: H2TVPNController
    let connect: () -> Void
    #if os(iOS)
    var serverAddress = ""
    var selectServer: (() -> Void)?
    #endif

    private var statusColor: Color {
        guard vpn.running else { return .secondary }
        #if os(macOS)
        if vpn.recoveryStatus != "Internet reachable" || vpn.profileExitUnavailable { return .orange }
        #else
        if vpn.recoveryStatus != "Соединение работает" { return .orange }
        #endif
        return H2TStyle.accent
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                HStack(alignment: .center, spacing: 14) {
                    Image(systemName: vpn.running && statusColor == H2TStyle.accent ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(statusColor)
                        .frame(width: 58, height: 58)
                        .background(H2TStyle.accent.opacity(vpn.running ? 0.12 : 0.05),
                                    in: RoundedRectangle(cornerRadius: 17))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(vpn.state)
                            .font(.title2.weight(.bold))
                        Text(vpn.connectedIP.isEmpty ? "VPN Headscale" : vpn.connectedIP)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Circle()
                        .fill(statusColor)
                        .frame(width: 9, height: 9)
                }
                .padding(17)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 21))

                #if os(iOS)
                if let selectServer {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Сервер Headscale").font(.caption).foregroundStyle(.secondary)
                            Text(H2TServerAddress.displayName(serverAddress)).font(.subheadline.monospaced())
                        }
                        Spacer()
                        Button(serverAddress.isEmpty ? "Выбрать" : "Изменить", action: selectServer)
                            .buttonStyle(.bordered)
                            .disabled(vpn.busy)
                    }
                }
                #endif

                if let url = vpn.registrationURL {
                    Link(destination: url) {
                        Label("Открыть регистрацию", systemImage: "arrow.up.right.square")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                if !vpn.running && !vpn.details.isEmpty {
                    Text(vpn.details).font(.footnote).foregroundStyle(.secondary)
                }

                Button(action: vpn.active ? { vpn.disconnect() } : connect) {
                    Text(vpn.active ? "Отключить VPN" : "Подключиться")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(vpn.active ? .red : H2TStyle.accent)
                .disabled(vpn.busy)

                H2TProfileSummary(vpn: vpn)
                HStack {
                    NavigationLink("Проверка соединения") { H2TConnectivityView(vpn: vpn) }
                    Spacer()
                    if vpn.running { Button("Проверить сейчас") { vpn.checkHealthNow() } }
                }
                if vpn.running, let date = vpn.recoveryLastSuccess {
                    Text("Последняя проверка в \(date.formatted(date: .omitted, time: .standard))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Приём", systemImage: "arrow.down")
                            .font(.caption)
                            .foregroundStyle(H2TStyle.accent)
                        Text(vpn.formattedBytes(vpn.downloadBytesPerSecond) + "/с")
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)
                        Text(vpn.formattedBytes(vpn.rxBytes) + " передано")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: 1, height: 54)
                    Spacer()
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Отправка", systemImage: "arrow.up")
                            .font(.caption)
                            .foregroundStyle(H2TStyle.indigo)
                        Text(vpn.formattedBytes(vpn.uploadBytesPerSecond) + "/с")
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)
                        Text(vpn.formattedBytes(vpn.txBytes) + " передано")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(17)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 21))

                H2TTrafficChart(samples: vpn.rateHistory)
                H2TPinnedDevices(vpn: vpn)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        #if os(macOS)
        .background(Color(nsColor: .windowBackgroundColor))
        #else
        .background(Color(uiColor: .systemGroupedBackground))
        #endif
        .refreshable { vpn.refreshDevices() }
        .navigationTitle("ZHeadscale")
    }
}

#endif

struct H2TEmptyView: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "network").font(.largeTitle).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(subtitle).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }
}

struct H2TPeerDetailView: View {
    @ObservedObject var vpn: H2TVPNController
    let deviceID: String
    init(vpn: H2TVPNController, device: H2TDevice) {
        self.vpn = vpn
        self.deviceID = device.id
    }

    var body: some View {
        if let current = vpn.devices.first(where: { $0.id == deviceID }) {
            H2TCurrentPeerDetail(vpn: vpn, device: current)
        } else {
            VStack(spacing: 16) {
                Image(systemName: "network.slash").font(.largeTitle).foregroundStyle(.secondary)
                Text(vpn.running ? "Устройства нет в текущем списке сети" : "VPN отключён")
                    .multilineTextAlignment(.center)
                if vpn.running { Button("Обновить список") { vpn.refreshDevices() } }
            }
            .padding()
            .navigationTitle("Устройство")
        }
    }
}

private struct H2TCurrentPeerDetail: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    let device: H2TDevice

    private var routeDescription: String {
        if !device.online { return "Устройство не в сети" }
        if !device.directAddress.isEmpty { return "Прямое соединение · " + device.directAddress }
        if !device.relay.isEmpty { return "Регион DERP: " + device.relay }
        return "Маршрут ещё не установлен"
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    #if os(iOS)
                    ZTile(device.symbol)
                    #else
                    Image(systemName: device.symbol).font(.title).foregroundStyle(H2TStyle.accent)
                    #endif
                    VStack(alignment: .leading, spacing: 4) {
                        Text(admin.node(for: device.ips)?.title ?? device.title).font(.title2.weight(.bold))
                        Text(device.online ? "В сети" : "Не в сети")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(device.online ? H2TStyle.accent : .secondary)
                    }
                }
                .padding(.vertical, 8)
            }
            #if os(iOS)
            if !device.selfDevice && device.ips.contains(where: ZRouterEndpoint.address) {
                Section {
                    NavigationLink { ZRouterDetail(vpn: vpn, peer: device) } label: {
                        Label("TailscaleKeen", systemImage: "wifi.router")
                    }
                    .disabled(!vpn.running || !device.online)
                }
            }
            #endif
            Section("Соединение") {
                H2TLabelRow("Маршрут", value: routeDescription)
                ForEach(device.ips, id: \.self) { address in
                    Button { h2tCopy(address) } label: {
                        H2TLabelRow(address.contains(":") ? "IPv6" : "IPv4") {
                            HStack(spacing: 8) {
                                Text(address).font(.subheadline.monospaced())
                                Image(systemName: "doc.on.doc").font(.caption)
                            }
                        }
                    }.accessibilityHint("Скопировать адрес")
                }
                if device.exitNodeOption {
                    Label("Доступен как Exit Node", systemImage: "globe.europe.africa.fill")
                        .foregroundStyle(H2TStyle.indigo)
                }
                Button {
                    vpn.ping(device)
                } label: {
                    HStack {
                        Label("Проверить отклик", systemImage: "waveform.path")
                        Spacer()
                        if vpn.pingBusy.contains(device.id) { ProgressView() }
                    }
                }
                .disabled(!vpn.running || !device.online || device.selfDevice || device.pingAddress == nil || vpn.pingBusy.contains(device.id))
                if device.pingAddress == nil {
                    Text("Для этой проверки нужен IPv4-адрес.").font(.footnote).foregroundStyle(.secondary)
                }
                #if os(iOS)
                if !device.selfDevice {
                    NavigationLink {
                        ZTaildropView(vpn: vpn, recipientID: device.id)
                    } label: {
                        Label("Отправить файл", systemImage: "paperplane")
                    }
                    .disabled(!vpn.running || !device.online || vpn.providerUnavailable)
                }
                #endif
                if let result = vpn.pingResults[device.id] {
                    Text(result)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
            if let managed = admin.node(for: device.ips) {
                Section("Управление Headscale") {
                    NavigationLink("Управлять устройством") {
                        H2TAdminDeviceView(nodeID: managed.id, currentIPs: [vpn.connectedIP])
                    }
                    H2TLabelRow("Владелец", value: managed.user?.title ?? "Устройство с тегом")
                }
            }
            H2TPeerBookmarks(vpn: vpn, device: device)
            Section("Об устройстве") {
                H2TLabelRow("Система", value: device.os.isEmpty ? "Неизвестно" : device.os)
                if !device.dnsName.isEmpty {
                    Button { h2tCopy(device.dnsName) } label: {
                        H2TLabelRow("Имя в DNS", value: device.dnsName)
                    }.accessibilityHint("Скопировать имя")
                }
            }
            #if os(iOS)
            if device.exitNodeOption && !device.selfDevice {
                Section {
                    NavigationLink("Выбрать Exit Node") { ZExitNodeView(vpn: vpn) }
                }
            }
            #endif
        }
        .navigationTitle("Устройство")
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

#if os(macOS)
struct H2TDevicesView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @State private var search = ""

    private var filtered: [H2TDevice] {
        vpn.devices.filter {
            search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
                || $0.address.contains(search)
                || $0.dnsName.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        if admin.enabled { H2TManagedDevicesView(vpn: vpn) }
        else {
        List {
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .foregroundStyle(H2TStyle.accent)
                    Text("В сети · \(vpn.devices.filter { $0.online }.count)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("Всего · \(vpn.devices.count)")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
            }
            if filtered.isEmpty {
                H2TEmptyView(title: vpn.running ? "Устройства не найдены" : "VPN отключён",
                             subtitle: vpn.running ? "Попробуйте изменить запрос." : "Подключитесь к Headscale, чтобы увидеть устройства.")
                    .listRowBackground(Color.clear)
            } else {
                Section("Сеть Headscale") {
                    ForEach(filtered) { device in
                        NavigationLink {
                            H2TPeerDetailView(vpn: vpn, device: device)
                        } label: {
                            H2TDeviceRow(device: device)
                        }
                        .contextMenu {
                            Button {
                                h2tCopy(device.address)
                            } label: {
                                Label("Скопировать IP", systemImage: "doc.on.doc")
                            }
                            Button {
                                vpn.ping(device)
                            } label: {
                                Label("Пинг", systemImage: "waveform.path")
                            }
                            .disabled(!device.online || device.selfDevice || !vpn.running)
                        }
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .h2tSearchable(text: $search, prompt: "Поиск устройств")
        .refreshable { vpn.refreshDevices() }
        .navigationTitle("Устройства")
        }
    }
}

struct H2TSettingsView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @Binding var controlURL: String
    @Binding var nodeName: String
    #if os(iOS)
    var selectServer: (() -> Void)?
    #endif
    @State private var renameDraft = ""
    @State private var showingRename = false

    var body: some View {
        List {
            Section("Это устройство") {
                H2TLabelRow("Имя", value: vpn.hostname.isEmpty ? nodeName : vpn.hostname)
                Button("Переименовать устройство") { renameDraft = vpn.hostname.isEmpty ? nodeName : vpn.hostname; showingRename = true }
                    .disabled(!vpn.running || vpn.managementBusy)
                H2TLabelRow("IP в приватной сети", value: vpn.connectedIP.isEmpty ? "—" : vpn.connectedIP)
                H2TLabelRow("Публичный IP · IPv4") {
                    if vpn.publicIPBusy && vpn.publicIP.isEmpty { ProgressView() }
                    else { Text(vpn.publicIP.isEmpty ? "Недоступно" : vpn.publicIP).font(.system(.body, design: .monospaced)) }
                }
                if !vpn.publicIPError.isEmpty {
                    Text(vpn.publicIPError).font(.footnote).foregroundStyle(.secondary)
                }
                NavigationLink("Проверка соединения") { H2TConnectivityView(vpn: vpn) }
            }
            Section("Маршрутизация") {
                NavigationLink {
                    H2TNetworkProfilesView(vpn: vpn)
                } label: {
                    Label("Профили сети", systemImage: "list.bullet.rectangle")
                }
                #if os(iOS)
                NavigationLink("Локальные сети") { H2TWiFiGatewayView(vpn: vpn) }
                #endif
            }
            Section("Управление Headscale") {
                NavigationLink(admin.enabled ? "Подключение администратора" : "Добавить доступ администратора") { H2TAdminAccessView() }
            }
            #if os(macOS)
            Section("Служба VPN") {
                Text("VPN запускается автоматически и работает после закрытия окна. Кнопка отключения приостанавливает VPN до следующего подключения.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #else
            Section("Для разработчиков") {
                Toggle("Совместимость с локальным JIT", isOn: Binding(
                    get: { vpn.localJITEnabled }, set: { vpn.setLocalJITEnabled($0) }
                ))
                if vpn.active && vpn.localJITEnabled != vpn.localJITActive {
                    Text("Переподключите VPN, чтобы применить настройку.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("При подключении ZHeadscale совместимые инструменты JIT могут обращаться к iPhone по адресу 10.7.0.1. Сопряжение и запуск JIT выполняет сам инструмент.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Автоподключение VPN") {
                H2TLabelRow("Подключаться автоматически", value: vpn.connectionPaused ? "Приостановлено" : (vpn.onDemandEnabled ? "Включено" : "Настраивается…"))
                Text(vpn.connectionPaused ? "Автоподключение приостановлено. Для возобновления нажмите «Подключиться» на главном экране." : "VPN запускается при подключении к Wi-Fi или мобильной сети, даже если приложение закрыто. Кнопка отключения приостанавливает автоподключение.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
            Section("Трафик за сеанс") {
                H2TLabelRow("Получено", value: vpn.formattedBytes(vpn.rxBytes))
                H2TLabelRow("Отправлено", value: vpn.formattedBytes(vpn.txBytes))
                H2TLabelRow("Скорость приёма", value: vpn.formattedBytes(vpn.downloadBytesPerSecond) + "/с")
                H2TLabelRow("Скорость отправки", value: vpn.formattedBytes(vpn.uploadBytesPerSecond) + "/с")
                Text("Статистика учитывает трафик текущего VPN-сеанса.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Сервер Headscale") {
                #if os(iOS)
                H2TLabelRow("Адрес", value: H2TServerAddress.displayName(vpn.configuredServerAddress ?? controlURL))
                if let selectServer {
                    Button("Выбрать сервер", action: selectServer).disabled(vpn.busy)
                }
                #else
                TextField("HTTPS-адрес сервера", text: $controlURL)
                    .h2tInput(url: true)
                Text("Изменение применяется при следующем подключении.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
            if !vpn.managementError.isEmpty {
                Section("Последнее действие") { Text(vpn.managementError).foregroundStyle(.red) }
            }
            Section("Диагностика") {
                H2TLabelRow("VPN", value: vpn.state)
                H2TLabelRow("Устройства", value: "\(max(0, vpn.devices.count - 1))")
                H2TLabelRow("DNS-серверы Headscale", value: vpn.dnsServers.isEmpty ? "Системные" : vpn.dnsServers.joined(separator: ", "))
                H2TLabelRow("Домены поиска", value: vpn.dnsDomains.isEmpty ? "Нет" : vpn.dnsDomains.joined(separator: ", "))
                Button("Обновить список устройств") { vpn.refreshDevices() }.disabled(!vpn.running)
                Button("Перечитать профиль VPN") { vpn.reloadProfile() }
            }
            Section {
                Text("ZHeadscale \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .pickerStyle(.menu)
        .navigationTitle("Настройки")
        .alert("Переименовать устройство", isPresented: $showingRename) {
            TextField("Имя узла", text: $renameDraft)
                .h2tInput()
            Button("Отмена", role: .cancel) { }
            Button("Сохранить") {
                vpn.rename(to: renameDraft) { ok in
                    if ok { nodeName = renameDraft }
                }
            }
        } message: { Text("Имя изменится в Headscale. Регистрация устройства сохранится.") }
    }
}

#endif

struct H2TConnectivityView: View {
    @ObservedObject var vpn: H2TVPNController
    #if os(iOS)
    @State private var sharing = false
    #endif
    var body: some View {
        List {
            Section {
                H2TLabelRow("VPN", value: vpn.state)
                H2TLabelRow("Публичный IPv4", value: vpn.publicIP.isEmpty ? "—" : vpn.publicIP)
                H2TLabelRow("Маршрут", value: vpn.exitNodeID.isEmpty ? "Прямой интернет" : "Узел выхода")
                Button { vpn.runConnectivityChecks() } label: {
                    HStack {
                        Text(vpn.diagnosticsRunning ? "Выполняю проверку…" : "Проверить соединение")
                        if vpn.diagnosticsRunning { Spacer(); ProgressView() }
                    }
                }.disabled(vpn.diagnosticsRunning || vpn.managementBusy)
            } footer: {
                Text("Проверка измеряет доступ в интернет, работу публичного DNS, разрешение имён в Headscale и отклик устройства. Для проверки интернета используется Cloudflare.")
            }
            #if os(iOS)
            ZNetworkAlerts(vpn: vpn)
            #endif
            Section("Автоматическое восстановление") {
                H2TLabelRow("Состояние", value: vpn.running ? (vpn.recoveryStatus.isEmpty ? "Начинаю проверку" : vpn.recoveryStatus) : "Неактивно")
                #if os(macOS)
                Text("При смене сети приложение проверяет соединение. Если узел выхода перестал отвечать, ZHeadscale проверит доступ к вашему серверу перед восстановлением туннеля.")
                    .font(.footnote).foregroundStyle(.secondary)
                #else
                Text("Проверки выполняются при смене сети и периодически при включённом VPN. Могут использоваться Cloudflare, Google и ваш Headscale. После отключения восстановление приостанавливается.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
                Button("Проверить сейчас") { vpn.checkHealthNow() }.disabled(!vpn.running)
                if vpn.running, let next = vpn.recoveryNextCheck {
                    H2TLabelRow("Следующая проверка", value: next.formatted(date: .omitted, time: .standard))
                }
                Button("Восстановить соединение") { vpn.repairConnection() }
                    .disabled(!vpn.running || vpn.managementBusy)
                if let checked = vpn.recoveryCheckedAt {
                    H2TLabelRow("Последняя автоматическая проверка", value: checked.formatted(date: .omitted, time: .standard))
                    Text(vpn.recoveryLastCheck).font(.footnote).foregroundStyle(.secondary)
                }
                if !vpn.recoveryEvents.isEmpty {
                    DisclosureGroup("Последние события") {
                        ForEach(Array(vpn.recoveryEvents.reversed().enumerated()), id: \.offset) { _, event in
                            Text(event).font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
            Section {
                NavigationLink("Диагностика принтеров") { H2TPrinterDiagnostics() }
                if !vpn.recoveryEvents.isEmpty {
                    #if os(macOS)
                    ShareLink(item: vpn.recoveryEvents.joined(separator: "\n")) {
                        Text("Поделиться журналом подключения")
                    }
                    #else
                    Button("Поделиться журналом подключения") { sharing = true }
                    #endif
                }
            }
            if !vpn.diagnosticResults.isEmpty {
                Section("Результаты") {
                    ForEach(vpn.diagnosticResults) { result in
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: result.passed ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .foregroundStyle(result.passed ? H2TStyle.accent : .orange)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(result.id).font(.headline)
                                Text(result.detail).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }.padding(.vertical, 3)
                    }
                }
            }
            if let checked = vpn.diagnosticsCheckedAt, !vpn.diagnosticsRunning {
                Text("Последняя проверка в \(checked.formatted(date: .omitted, time: .standard))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        #if os(iOS)
        .sheet(isPresented: $sharing) {
            H2TShareReport(text: vpn.recoveryEvents.joined(separator: "\n"))
        }
        #endif
        .navigationTitle("Соединение")
        .onAppear { vpn.refreshPublicIP() }
    }
}

#if !os(macOS)
@main
struct ZHeadscaleApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var vpn = H2TVPNController.shared
    @StateObject private var admin = H2TAdminStore()
    @State private var choosingServer = false
    @State private var widgetRoute: ZHSWidgetRoute?
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @AppStorage("headscaleNodeName") private var nodeName = "iphone"
    @AppStorage("lastCustomHeadscaleURL") private var lastCustom = ""

    init() {
        ZRouterRefresh.shared.register()
        ZCloudPhotos.shared.register()
    }

    private var currentServer: String { vpn.configuredServerAddress ?? controlURL }

    private func connectSaved() {
        if let address = H2TServerAddress.normalize(currentServer) {
            vpn.connect(controlURL: address, hostname: nodeName)
        } else {
            choosingServer = true
        }
    }

    var body: some Scene {
        WindowGroup {
            H2TNavigation {
                ZNetworkView(vpn: vpn, server: currentServer, deviceName: $nodeName,
                             connect: connectSaved, chooseServer: { choosingServer = true })
            }
            .environmentObject(admin)
            .environment(\.locale, Locale(identifier: "ru_RU"))
            .sheet(isPresented: $choosingServer) {
                H2TServerSetupView(address: currentServer, lastCustom: lastCustom, deviceName: nodeName) { address, hostname, key, finish in
                    vpn.connect(controlURL: address, hostname: hostname, authKey: key) { success in
                        if success {
                            controlURL = address
                            nodeName = hostname
                            if address != H2TServerAddress.personal { lastCustom = address }
                        }
                        finish(success ? nil : vpn.details)
                    }
                }
            }
            .onOpenURL { url in
                guard !choosingServer, let route = ZHSWidgetRoute(url: url) else { return }
                widgetRoute = route
            }
            .sheet(item: $widgetRoute) { route in
                H2TNavigation {
                    Group {
                        switch route {
                        case .exit, .start, .pause, .resume, .stop:
                            ZExitNodeView(vpn: vpn, requestedAction: route).id(route)
                        case .files: ZTaildropView(vpn: vpn, inboxOnly: true)
                        case .routers: ZRouterDirectory(vpn: vpn)
                        case .health: H2TConnectivityView(vpn: vpn)
                        }
                    }
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { widgetRoute = nil }
                        }
                    }
                }
                .environmentObject(admin)
                .tint(H2TStyle.accent)
            }
            .onChange(of: currentServer) { _, address in
                admin.setActiveServer(address)
                admin.refresh(force: true)
            }
            .tint(H2TStyle.accent)
            .onAppear {
                ZCloudPhotos.shared.foreground()
                admin.setActiveServer(currentServer)
                vpn.refreshExtensionStatus()
                vpn.refreshDevices()
                if vpn.tunnelReady { vpn.refreshPublicIP(force: true) }
                admin.refresh()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { vpn.suspendMeasurements() }
                if phase == .active {
                    ZCloudPhotos.shared.foreground()
                    ZHSActivityController.shared.becameActive()
                    admin.refresh(force: true)
                    if vpn.tunnelReady { vpn.refreshPublicIP(force: true) }
                    vpn.refreshExtensionStatus()
                    vpn.refreshDevices()
                }
            }
            .task(id: scenePhase == .active ? (vpn.active ? 2 : 1) : 0) {
                guard scenePhase == .active else { return }
                var ticks = 0
                while !Task.isCancelled {
                    let saving = ProcessInfo.processInfo.isLowPowerModeEnabled
                    let stable = vpn.tunnelReady && !vpn.networkWarning && !vpn.busy && !vpn.savingAutoConnect
                    let interval = vpn.active || vpn.busy ? (stable && saving ? 3 : 1) : (saving ? 15 : 5)
                    do { try await Task.sleep(for: .seconds(interval)) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    admin.refresh()
                    guard vpn.active else { ticks = 0; continue }
                    vpn.refreshExtensionStatus()
                    if vpn.tunnelReady { vpn.refreshPublicIP() }
                    ticks += 1
                    if ticks >= 3 {
                        ticks = 0
                        vpn.refreshDevices()
                    }
                }
            }
        }
    }
}

#endif


func h2tCopy(_ text: String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

extension View {
    @ViewBuilder func h2tInput(url: Bool = false) -> some View {
        #if os(macOS)
        autocorrectionDisabled()
        #else
        textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(url ? .URL : .default)
        #endif
    }

    @ViewBuilder func h2tSearchable(text: Binding<String>, prompt: String) -> some View {
        #if os(macOS)
        searchable(text: text, prompt: prompt)
        #else
        searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        #endif
    }
}


struct H2TLabelRow<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        LabeledContent(title) { content }
    }
}

extension H2TLabelRow where Content == Text {
    init(_ title: String, value: String) {
        self.init(title) { Text(value).foregroundStyle(.secondary) }
    }
}

struct H2TNavigation<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        NavigationStack { content() }
    }
}
