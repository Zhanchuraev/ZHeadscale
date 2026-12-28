import CryptoKit
import Foundation
import NetworkExtension
import UserNotifications
import Network
import Darwin
#if SWIFT_PACKAGE
import GoTunnelBridge
#endif

// Head to Tail: native iOS Packet Tunnel using the embedded Go Tailscale engine.
// The host configures an HTTPS Headscale controlURL in its VPN profile.
// Keep the existing persistent identity and signing configuration intact.
@objc(H2TWiFiPacketTunnelProvider)
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private var packetPump: H2TPacketFlowPump?
    private var localJITEnabled = false
    private var allowLocalNetwork = false
    private var useNetworkDNSInSplitTunnel = false
    private var startupCompletion: ((Error?) -> Void)?
    // The Go bridge owns a single runtime. Keep stop/start in submission
    // order even when a user toggles VPN before the previous start returns.
    private let lifecycleQueue = DispatchQueue(label: "dev.headtotail.lifecycle", qos: .userInitiated)
    private var policyTimer: DispatchSourceTimer?
    private var networkMonitor: NWPathMonitor?
    private var recoveryPolicy = H2TRecoveryPolicy()
    private var recoveryWork: DispatchWorkItem?
    private var pressureMonitor: DispatchSourceMemoryPressure?
    private var lastPressureTrim = -Double.infinity
    private let recoveryQueue = DispatchQueue(label: "dev.headtotail.recovery", qos: .utility)
    private var recoveryEpoch = 0 {
        didSet {
            recoveryPolicy.changedContext()
            observationEpoch = UUID().uuidString
            preferences.set(observationEpoch, forKey: "recoveryEpoch")
            preferences.set(false, forKey: "recoveryExitUnavailable")
            hostObservation = nil
            lightProbe = false
        }
    }
    private var observationEpoch = UUID().uuidString
    private var hostObservation: (time: TimeInterval, ok: Bool)?
    private var lightProbe = false
    private var manualRepairPending = false
    private var pathClass = "Сеть"
    private var lowData = false
    private var degradationStarted: TimeInterval?
    private var watch = ZNetworkWatch()
    private var lastGoodStatus = ""
    private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private var recoveryInFlight = false
    private var recoveryOperation = 0
    private var recoveryStopped = true
    private var pathAvailable = false
    private var pathSignature: String?
    private let profileQueue = DispatchQueue(label: "dev.headtotail.profile", qos: .userInitiated)
    private var startupPathMonitor: NWPathMonitor?
    private var startupIP: String?
    private var profileInterface: H2TProfileNetwork?
    private var physicalInterfaces = [String: String]()
    private var preferredInterface: String?
    private var ethernetBindings = [String: String]()
    // Without an SSID, only accept an explicit grant for this path. Rotate on
    // every path update, wake, link/address loss, or new VPN process.
    private var anonymousWiFiBindings = [String: String]()
    private var wifiNameChecked = false
    private var physicalWiFiSSID = ""
    private var gatewayRevision = 0
    private var appliedGatewayRevision: Int?
    private var lastGateway: GatewayRequest?
    // The bridge and NEPacketTunnelNetworkSettings complete independently.
    // Expose an action only after both acknowledged the exact same pin.
    private var appliedList: H2TListPin?
    private var confirmedList: H2TListPin? {
        guard appliedGatewayRevision == gatewayRevision, !profileNeedsReconcile, !incomingNeedsRefresh,
              !preferences.bool(forKey: "fullTunnel"), lastGateway?.externalRoutes == true,
              let pin = lastGateway?.listPin, pin == appliedList else { return nil }
        return pin
    }
    private var lastGatewayRefresh: TimeInterval = 0
    private var routeInterface = ""
    private var appliedIncoming = [String]()
    private var appliedSites = [String]()
    private var siteStatus = ""
    private var currentReceive = H2TReceivePolicy()
    private var incomingNeedsRefresh = false
    private var gatewayMessage = "Выключено"

    private func reportRoutes() {
        let accepting = currentReceive.enabled
        let lanCount = appliedIncoming.filter(H2TWiFiRoutes.isPrivateLAN).count
        let sites = appliedIncoming.count - lanCount
        let text: String
        if !accepting { text = "" }
        else if preferences.bool(forKey: "fullTunnel") { text = "Приём отдельных маршрутов приостановлен на время использования Exit Node." }
        else if currentReceive.legacyAll { text = "Принято сетей IPv4: \(appliedIncoming.count)" }
        else {
            let lan = currentReceive.lan ? "Локальных сетей: \(lanCount)" : ""
            let external = !currentReceive.usesExternal ? "" : (sites > 0 ? "Внешних маршрутов: \(sites)" : "Ожидаю внешние маршруты от выбранных устройств.")
            text = [lan, external, currentReceive.siteKeys.isEmpty ? "" : siteStatus].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        let warning = accepting && incomingNeedsRefresh ? "Не удалось обновить список маршрутов. Повторю автоматически." : ""
        let limit = accepting && appliedIncoming.count >= H2TWiFiRoutes.maximumIncoming
            ? "Достигнут предел приёма 1024 маршрутов. Локальные сети имеют приоритет." : ""
        let parts = [accepting && gatewayMessage == "Выключено" ? "" : gatewayMessage, text, warning, limit]
        preferences.set(parts.filter { !$0.isEmpty }.joined(separator: " · "), forKey: "wifiGatewayStatus")
    }

    private var unknownSSIDSince: TimeInterval?
    private var profileRetry: DispatchWorkItem?
    private var profileNeedsReconcile = false
    private var policyLookup = 0
    private var policyChanging = false
    private var generation = 0
    private var startupDeadline: TimeInterval = 0
    private let preferences = UserDefaults.standard
    private var runtimeServer = ""
    private var widgetConnectedAt: Date?
    private var lastWidgetPoll = Date.distantPast

    // The extension is the source of truth, including when the app is suspended.
    private func refreshWidget(force: Bool = true) {
        guard force || Date().timeIntervalSince(lastWidgetPoll) > 590 else { return }
        lastWidgetPoll = Date()
        let connected = preferences.string(forKey: "tunnelState") == "connected"
        let state = ZHSWidgetSnapshot.make(connected: connected,
            phase: preferences.string(forKey: "wifiGatewayPhase") ?? "",
            exitID: preferences.string(forKey: "activeExitNodeID") ?? "",
            subnets: preferences.string(forKey: "advertisedSubnet") ?? "",
            since: preferences.object(forKey: "exitStartedAt") as? Date ?? widgetConnectedAt,
            pausedAt: preferences.dictionary(forKey: "wifiGatewaySettings")?["exitPausedAt"] as? Date,
            independent: preferences.dictionary(forKey: "wifiGatewaySettings")?["independentExit"] as? Bool == true,
            warning: preferences.bool(forKey: "networkWarning"),
            routeCount: appliedIncoming.filter(H2TWiFiRoutes.isPublicSite).count,
            externalRoutes: appliedGatewayRevision == gatewayRevision && !preferences.bool(forKey: "fullTunnel")
                ? lastGateway?.externalRoutes : nil,
            listToken: confirmedList?.token, listEnabled: confirmedList.map { !$0.paused })
        ZHSWidgetStore.publish(state)
    }
    private var pendingRegistrationURL = ""
    private var startupSender: H2TStartupSender?
    private var controlChannel: H2TControlChannel.Listener?

    private func publish(_ state: String, error: String = "", ip: String = "", registrationURL: String = "") {
        preferences.set(state, forKey: "tunnelState")
        preferences.set(error, forKey: "tunnelError")
        preferences.set(ip, forKey: "tunnelIP")
        if state == "connected" {
            if widgetConnectedAt == nil { widgetConnectedAt = Date() }
        } else {
            widgetConnectedAt = nil
            preferences.removeObject(forKey: "exitStartedAt")
        }
        refreshWidget()
        pendingRegistrationURL = registrationURL
        if state == "error" || state == "stopped" {
            preferences.removeObject(forKey: "tunnelSessionOpen")
            pressureMonitor?.cancel()
            pressureMonitor = nil
            controlChannel = nil
        }
        switch state {
        case "starting": startupSender?.send(H2TStartupEvent(phase: .starting))
        case "awaiting-registration": startupSender?.send(H2TStartupEvent(phase: .registration, message: registrationURL))
        case "error":
            startupSender?.send(H2TStartupEvent(phase: .failed, message: error))
            startupSender = nil
        case "connected", "stopped": startupSender = nil
        default: break
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        guard let data = try? JSONSerialization.jsonObject(with: messageData) as? [String: String],
              let action = data["action"],
              let raw = String(data: messageData, encoding: .utf8) else {
            completionHandler?(replyData(ok: false, error: "Некорректный запрос управления"))
            return
        }
        if action == H2TVPNRuntime.messageAction {
            DispatchQueue.main.async {
                guard data["server"] == self.runtimeServer, !self.runtimeServer.isEmpty else {
                    completionHandler?(self.replyData(ok: false, error: "VPN-расширение запускается"))
                    return
                }
                let networks = self.connectedNetworks()?.ipv4 ?? []
                let preferred = networks.first { $0.interface == self.preferredInterface }
                let report = H2TVPNRuntime(from: self.preferences, server: self.runtimeServer,
                                          registrationURL: self.pendingRegistrationURL,
                                          localWiFiSubnet: preferred?.subnet,
                                          localNetworks: networks,
                                          gatewaySettled: self.appliedGatewayRevision == self.gatewayRevision,
                                          incoming: self.incomingNeedsRefresh ||
                                              self.profileNeedsReconcile || self.appliedGatewayRevision != self.gatewayRevision
                                              ? nil : self.appliedIncoming,
                                          routeScope: self.lastGateway?.routeScope,
                                          externalRoutes: self.lastGateway?.externalRoutes,
                                          listPin: self.confirmedList,
                                          traffic: self.packetPump?.trafficSnapshot())
                completionHandler?(try? JSONEncoder().encode(report))
            }
            return
        }
        if action == H2TVPNPreferences.messageAction {
            DispatchQueue.main.async {
                guard data["server"] == self.runtimeServer,
                      let value = data["value"], let payload = Data(base64Encoded: value) else {
                    completionHandler?(self.replyData(ok: false, error: "Настройки относятся к другому серверу"))
                    return
                }
                do {
                    let currentGateway = self.preferences.dictionary(forKey: "wifiGatewaySettings")
                        .map(H2TVPNPreferences.WiFiGateway.init)
                    let updated = try PropertyListDecoder().decode(H2TVPNPreferences.self, from: payload)
                    try updated.install(in: self.preferences)
                    if updated.wifiGateway != currentGateway,
                       updated.wifiGateway?.sameLocalAndExit(as: currentGateway ?? .init([:])) != true {
                        self.suspendWiFiGateway()
                    }
                    self.policyLookup += 1
                    self.checkNetworkPolicy()
                    completionHandler?(self.replyData(ok: true, error: ""))
                } catch {
                    completionHandler?(self.replyData(ok: false, error: error.localizedDescription))
                }
            }
            return
        }
        if action == "repair" || action == "checkHealth" || action == "healthObservation" {
            DispatchQueue.main.async {
                guard self.recoveryAllowed else {
                    completionHandler?(self.replyData(ok: false, error: "Подключите VPN перед восстановлением"))
                    return
                }
                guard action == "healthObservation" || self.pathAvailable else {
                    self.setRecoveryStatus("Ожидаю сеть")
                    completionHandler?(self.replyData(ok: false, error: "Нет подключения к сети. Проверка начнётся автоматически, когда сеть появится."))
                    return
                }
                if action == "healthObservation" {
                    if data["epoch"] == self.observationEpoch,
                       data["route"] == (self.preferences.string(forKey: "activeExitNodeID") ?? ""),
                       data["ip"] == self.preferences.string(forKey: "tunnelIP"),
                       let value = data["value"], ["ok", "failed"].contains(value) {
                        let isOK = value == "ok"
                        let previous = self.hostObservation?.ok
                        self.hostObservation = (self.uptime, isOK)
                        if self.pathAvailable && ((previous != false && !isOK) ||
                            (isOK && self.degradationStarted != nil)) {
                            self.scheduleRecovery(after: 1, refresh: false)
                        }
                    }
                } else {
                    self.setRecoveryStatus("Проверяю соединение", event: action == "repair" ? "Запущено восстановление" : "Запущена проверка")
                    self.scheduleRecovery(after: 0, refresh: action == "repair")
                }
                completionHandler?(self.replyData(ok: true, error: ""))
            }
            return
        }
        if ["siteCatalog", "taildrop-list", "taildrop-begin", "taildrop-upload", "taildrop-send",
            "taildrop-progress", "taildrop-cancel", "taildrop-read", "taildrop-delete"].contains(action) {
            DispatchQueue.main.async {
                guard messageData.count <= 144 * 1024, !self.runtimeServer.isEmpty,
                      data["server"] == self.runtimeServer, let ip = data["ip"], !ip.isEmpty,
                      ip == self.preferences.string(forKey: "tunnelIP"),
                      self.preferences.string(forKey: "tunnelState") == "connected" else {
                    completionHandler?(self.replyData(ok: false, error: "Нет активного подключения к выбранной сети Headscale."))
                    return
                }
                guard action == "siteCatalog" else {
                    self.forwardManagement(raw, completionHandler: completionHandler)
                    return
                }
                let session = self.generation
                let epoch = self.recoveryEpoch
                self.forwardManagement(raw) { response in
                    DispatchQueue.main.async {
                        guard session == self.generation, epoch == self.recoveryEpoch,
                              data["server"] == self.runtimeServer, ip == self.preferences.string(forKey: "tunnelIP") else {
                            completionHandler?(self.replyData(ok: false, error: "Сеть изменилась. Обновите списки."))
                            return
                        }
                        completionHandler?(response)
                    }
                }
            }
            return
        }
        guard ["status", "rename", "ping"].contains(action) else {
            completionHandler?(replyData(ok: false, error: "Неизвестная команда VPN"))
            return
        }
        forwardManagement(raw, completionHandler: completionHandler)
    }

    private func forwardManagement(_ raw: String, completionHandler: ((Data?) -> Void)?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let response = raw.withCString { pointer -> Data? in
                guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: pointer)) else { return nil }
                defer { H2TFreeCString(result) }
                return String(cString: result).data(using: .utf8)
            }
            completionHandler?(response)
        }
    }

    // Capture DNS during startup, before route changes. Applying either route
    // mode must not block on an additional LocalAPI request.
    private let dnsLock = NSLock()
    private var cachedDNS: (servers: [String], domains: [String], magic: Bool) = ([], [], false)

    private func captureDNS(_ snapshot: [String: Any]) {
        dnsLock.lock()
        cachedDNS = (snapshot["dnsServers"] as? [String] ?? [],
                     snapshot["dnsDomains"] as? [String] ?? [],
                     snapshot["magicDNS"] as? Bool ?? false)
        dnsLock.unlock()
    }

    private func managedSettings(ipv4: String, fullTunnel: Bool, lan: Bool? = nil, networkDNS: Bool? = nil, incoming: [String] = [], siteDomains: [String] = []) -> NEPacketTunnelNetworkSettings {
        dnsLock.lock()
        let dns = cachedDNS
        dnsLock.unlock()
        return h2tTunnelSettings(ipv4: ipv4, fullTunnel: fullTunnel,
                                 dnsServers: dns.servers, dnsDomains: dns.domains, magicDNS: dns.magic,
                                 localJIT: localJITEnabled, allowLocalNetwork: lan ?? allowLocalNetwork,
                                 localWiFiPrefix: localWiFiSubnet,
                                 useNetworkDNSInSplitTunnel: networkDNS ?? useNetworkDNSInSplitTunnel, incomingRoutes: incoming, siteDomains: siteDomains)
    }

    private func startPolicyMonitoring() {
        // NE already holds the startup routes. Keep their snapshot until a
        // successful refresh or an explicit opt-out replaces them.
        stopPolicyMonitoring(preserveRoutes: true)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: .seconds(15))
        timer.setEventHandler { [weak self] in
            self?.checkNetworkPolicy()
            if let self, self.recoveryAllowed, !self.pathAvailable {
                self.sampleIncident("Нет подключения к сети")
            }
            self?.refreshWidget(force: false)
        }
        policyTimer = timer
        timer.resume()
        let monitor = NWPathMonitor()
        recoveryStopped = false
        recoveryPolicy = H2TRecoveryPolicy(reconnects: preferences.array(forKey: "recoveryReconnects") as? [Double] ?? [])
        setRecoveryStatus("Проверяю соединение")
        let token = generation
        monitor.pathUpdateHandler = { [weak self] path in
            let kind: String
            if path.usesInterfaceType(.wifi) { kind = "Wi-Fi" }
            else if path.usesInterfaceType(.cellular) { kind = "Мобильная сеть" }
            else if path.usesInterfaceType(.wiredEthernet) { kind = "Проводная сеть" }
            else { kind = "Сеть" }
            let signature = "\(path.status == .satisfied)|\(kind)|\(path.supportsIPv4)|\(path.supportsIPv6)"
            DispatchQueue.main.async {
                guard let self, self.generation == token, !self.recoveryStopped else { return }
                self.pathClass = kind
                self.lowData = path.isConstrained
                self.observeProfilePath(path)
                // Invalidate lookups for the old path before requesting the
                // new profile. Even a matching signature can mean a new SSID.
                self.networkPathChanged(available: path.status == .satisfied, signature: signature)
                self.checkNetworkPolicy()
            }
        }
        networkMonitor = monitor
        monitor.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func stopPolicyMonitoring(preserveRoutes: Bool = false) {
        profileRetry?.cancel()
        profileRetry = nil
        startupPathMonitor?.cancel()
        startupPathMonitor = nil
        startupIP = nil
        policyTimer?.cancel()
        policyTimer = nil
        if !preserveRoutes {
            appliedIncoming = []
            appliedSites = []
            siteStatus = ""
            currentReceive = H2TReceivePolicy()
            incomingNeedsRefresh = false
            appliedList = nil
            lastGateway = nil
            routeInterface = ""
            gatewayMessage = "Выключено"
        }
        networkMonitor?.cancel()
        networkMonitor = nil
        policyChanging = false
        recoveryStopped = true
        recoveryOperation += 1
        recoveryInFlight = false
        degradationStarted = nil
        watch = ZNetworkWatch()
        preferences.removeObject(forKey: "networkWarning")
        lastGoodStatus = ""
        manualRepairPending = false
        recoveryEpoch += 1
        recoveryWork?.cancel()
        recoveryWork = nil
        preferences.removeObject(forKey: "recoveryNextCheck")
        preferences.removeObject(forKey: "recoveryLastSuccess")
        reasserting = false
        pathSignature = nil
        pathAvailable = false
    }

    // A path which cannot currently carry traffic has no profile match. In
    // particular, lack of an SSID does not identify a cellular interface.
    private func observeProfilePath(_ path: Network.NWPath) {
        let kind: H2TProfileNetwork?
        if path.status != .satisfied { kind = nil }
        else if path.usesInterfaceType(.wifi) { kind = .wifi(nil) }
        else if path.usesInterfaceType(.cellular) { kind = .cellular }
        else { kind = .other }
        var interfaces = [String: String]()
        var preferred: String?
        for adapter in path.availableInterfaces where kind != nil {
            let name = adapter.name
            switch adapter.type {
            case .wifi: interfaces[name] = "wifi"
            case .wiredEthernet: interfaces[name] = "ethernet"
            default: continue
            }
            if preferred == nil && path.usesInterfaceType(adapter.type) { preferred = name }
        }
        let link = preferred ?? path.availableInterfaces.first(where: {
            $0.type == .cellular && path.usesInterfaceType(.cellular)
        })?.name ?? ""
        let changed = physicalInterfaces != interfaces || profileInterface != kind || routeInterface != link
        routeInterface = link
        if changed || lastGateway?.hasAdvertisements == true {
            suspendWiFiGateway()
        }
        anonymousWiFiBindings.removeAll()
        wifiNameChecked = false
        physicalInterfaces = interfaces
        preferredInterface = preferred
        physicalWiFiSSID = ""
        // Drop any disconnected wired leases even if the next policy check is delayed.
        _ = connectedNetworks()
        preferences.removeObject(forKey: "networkSSID")
        if changed {
            unknownSSIDSince = nil
            policyLookup += 1
        }
        profileInterface = kind
    }

    private func retryProfile(after delay: Double = 0.4) {
        guard profileRetry == nil else { return }
        let token = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token else { return }
            self.profileRetry = nil
            self.checkNetworkPolicy()
        }
        profileRetry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func profileMayApply(_ token: Int) -> Bool {
        token == generation && (startupIP != nil || !recoveryStopped)
    }

    private func checkNetworkPolicy() {
        let token = generation
        guard profileMayApply(token) else { return }
        if startupIP != nil && uptime >= startupDeadline {
            failStartup(h2tError("Профиль сети не применился вовремя."))
            return
        }
        guard let interface = profileInterface else {
            updateWiFiGateway(for: nil)
            if startupIP != nil { retryProfile() }
            return
        }
        guard !policyChanging, !recoveryInFlight else { retryProfile(after: 1); return }
        policyLookup += 1
        let lookup = policyLookup
        if interface != .wifi(nil) && !physicalInterfaces.values.contains("wifi") {
            physicalWiFiSSID = ""
            applyNetworkProfile(interface)
            return
        }
        // A missing Wi-Fi entitlement or an unresponsive lookup must not hold
        // startup (including a wired or cellular exit) open indefinitely.
        let complete: (String?) -> Void = { [weak self] name in
            DispatchQueue.main.async {
                guard let self, self.profileMayApply(token), lookup == self.policyLookup,
                      self.profileInterface == interface else { return }
                self.policyLookup += 1
                // fetchCurrent names only the associated Wi-Fi. Never associate a
                // wired adapter or an ambiguous second interface with this SSID.
                self.physicalWiFiSSID = self.physicalInterfaces.values.filter { $0 == "wifi" }.count == 1
                    ? (name ?? "") : ""
                self.wifiNameChecked = true
                if !self.physicalWiFiSSID.isEmpty { self.anonymousWiFiBindings.removeAll() }
                if interface != .wifi(nil) {
                    self.applyNetworkProfile(interface)
                } else if let ssid = name, !ssid.isEmpty {
                    self.unknownSSIDSince = nil
                    self.applyNetworkProfile(.wifi(ssid))
                } else {
                    let now = ProcessInfo.processInfo.systemUptime
                    if self.unknownSSIDSince == nil { self.unknownSSIDSince = now }
                    let gateway = self.gatewayRequest(for: interface, defaults: self.preferences)
                    if now - (self.unknownSSIDSince ?? now) >= 4 || !gateway.subnet.isEmpty {
                        self.applyNetworkProfile(.wifi(nil))
                    } else {
                        // Keep independent internet sharing available while
                        // obtaining the SSID, without enabling any Wi-Fi routes.
                        if gateway.exit {
                            self.applyNetworkProfile(interface)
                            return
                        }
                        self.updateWiFiGateway(for: nil)
                        self.retryProfile(after: 1)
                    }
                }
            }
        }
        NEHotspotNetwork.fetchCurrent { complete($0?.ssid) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { complete(nil) }
    }

    private struct GatewayRequest: Equatable {
        var subnet = ""
        var localSubnet = ""
        var exit = false
        var receive = H2TReceivePolicy()
        var routeScope: String?
        var externalRoutes: Bool?
        var listPin: H2TListPin?
        var publicRoutes = ""
        var siteLists: [String: [String]] = [:]
        var link = ""
        var phase = H2TGatewayPhase.disabled
        var idleStatus = "Выключено"

        var hasAdvertisements: Bool { exit || !subnet.isEmpty || !publicRoutes.isEmpty }
    }

    private func suspendWiFiGateway() {
        gatewayRevision += 1
        lastGateway = nil
        preferences.removeObject(forKey: "advertisedSubnet")
        preferences.set(H2TGatewayPhase.waiting.rawValue, forKey: "wifiGatewayPhase")
        preferences.set("Проверяю подключение", forKey: "wifiGatewayStatus")
        H2TSuspendGateway()
        // Keep the original session time while the physical network is revalidated.
        refreshWidget()
    }

    private func gatewayRequest(for network: H2TProfileNetwork?, defaults: UserDefaults) -> GatewayRequest {
        guard let raw = defaults.dictionary(forKey: "wifiGatewaySettings") else { return GatewayRequest() }
        let settings = H2TVPNPreferences.WiFiGateway(raw)
        let independent = settings.providesExit(sharingLAN: false)
        var scope: String?
        if settings.routeSources != nil, let network, let document = try? H2TProfileDocument.load(from: defaults) {
            scope = document.routeSourceKey(server: runtimeServer, network: network)
        }
        let receive = settings.receivePolicy(scope: scope)
        let published = settings.sharePublic == true ? settings.publicRoutes ?? "" : ""
        let external = settings.siteReception(scope: scope)
        let routeScope = external != nil ? scope : nil
        let pin = external == true ? settings.listPin(scope: scope) : nil
        guard settings.enabled || independent || receive.enabled || !published.isEmpty else {
            return GatewayRequest(routeScope: routeScope, externalRoutes: external, listPin: pin)
        }
        guard network != nil, let connected = connectedNetworks() else {
            return GatewayRequest(phase: .waiting, idleStatus: "Ожидаю подключения к сети")
        }
        let selected = settings.selectedNetwork(in: connected.ipv4)
        var prefixes = [String]()
        if let selected { prefixes.append(selected.subnet) }
        for prefix in connected.ipv4.map(\.subnet) + connected.ipv6 where !prefixes.contains(prefix) {
            prefixes.append(prefix)
        }
        let exclusions = prefixes.joined(separator: ",")
        var request = GatewayRequest(localSubnet: exclusions, exit: independent, receive: receive,
                                     routeScope: routeScope, externalRoutes: external, listPin: pin,
                                     publicRoutes: published, siteLists: receive.readers.isEmpty ? [:] : settings.siteLists ?? [:], link: published.isEmpty ? "" : routeInterface)
        guard settings.enabled else { return request }
        guard let selected else {
            request.phase = .waiting
            if let local = settings.localSubnet, let name = settings.interface,
               connected.ipv4.contains(where: { $0.interface != name && H2TWiFiRoutes.overlaps($0.subnet, local) }) {
                request.idleStatus = "Адреса интерфейсов пересекаются. Проверьте выбранную сеть."
            } else if settings.kind == "wifi" && settings.ssid.isEmpty {
                request.idleStatus = "Подключение Wi-Fi изменилось. Выберите сеть и подтвердите доступ заново."
            } else if settings.kind == "ethernet" {
                request.idleStatus = "Выберите подключённую сеть Ethernet и подтвердите раздачу."
            } else {
                request.idleStatus = "Ожидаю выбранную сеть Wi-Fi «\(settings.ssid)»"
            }
            return request
        }
        guard let subnet = H2TWiFiRoutes.advertised(settings.subnet, on: selected.subnet) else {
            request.phase = .invalid
            request.idleStatus = "Проверьте адреса и подсети. Они должны входить в \(selected.subnet) и не пересекаться."
            return request
        }
        request.subnet = subnet
        request.exit = settings.providesExit(sharingLAN: true)
        return request
    }

    private func updateWiFiGateway(for network: H2TProfileNetwork?) {
        let defaults = preferences
        let request = gatewayRequest(for: network, defaults: defaults)
        let refresh = request == lastGateway
        if refresh {
            guard !request.publicRoutes.isEmpty, uptime - lastGatewayRefresh >= 45,
                  appliedGatewayRevision == gatewayRevision else { return }
        } else {
            if let previous = lastGateway, previous.subnet == request.subnet,
               previous.localSubnet == request.localSubnet, previous.exit == request.exit,
               previous.exit || !previous.subnet.isEmpty {
                // Commit the new list with one masked update. Suspending first
                // would withdraw unrelated LAN/default advertisements.
                gatewayRevision += 1
            } else {
                suspendWiFiGateway()
            }
            lastGateway = request
        }
        lastGatewayRefresh = uptime
        let revision = gatewayRevision
        let token = generation
        let sharing = request.hasAdvertisements
        if !refresh {
            defaults.set((sharing ? .applying : request.phase).rawValue, forKey: "wifiGatewayPhase")
            defaults.set(sharing ? "Проверяю маршрут…" : request.idleStatus, forKey: "wifiGatewayStatus")
        }
        profileQueue.async { [weak self] in
            guard let self, DispatchQueue.main.sync(execute: {
                guard self.generation == token, self.gatewayRevision == revision else { return false }
                if sharing && self.gatewayRequest(for: network, defaults: self.preferences) != request {
                    self.suspendWiFiGateway()
                    self.retryProfile()
                    return false
                }
                return true
            }) else { return }
            let reply = self.bridgeRecovery("wifiGateway", value: request.subnet, gatewayExit: request.exit,
                                            gatewayLAN: request.localSubnet, gatewayPublic: request.publicRoutes,
                                            gatewayInterface: request.link, receive: request.receive, siteLists: request.siteLists)
            DispatchQueue.main.async {
                guard self.generation == token, self.gatewayRevision == revision else { return }
                var status = request.idleStatus
                var phase = request.phase
                if reply["ok"] as? Bool != true {
                    self.lastGateway = nil
                    phase = .failed
                    status = reply["error"] as? String ?? "Не удалось применить маршрут"
                } else if !request.subnet.isEmpty {
                    self.preferences.set(request.subnet, forKey: "advertisedSubnet")
                    phase = request.exit ? .exit : .advertising
                    let routes = request.subnet.replacingOccurrences(of: ",", with: ", ")
                    status = "Объявлено в Headscale — \(routes)" + (request.exit ? " и Exit Node" : "")
                } else if request.exit {
                    phase = .exit
                    status = "Exit Node включён" + (request.phase == .disabled ? "" : ". " + request.idleStatus)
                }
                if phase != .failed, !request.publicRoutes.isEmpty {
                    let networks = reply["publicRoutes"] as? String ?? ""
                    let unavailable = reply["publicUnavailable"] as? Bool == true || networks.isEmpty
                    var info = unavailable
                        ? (reply["error"] as? String ?? "Не удалось подтвердить публичные маршруты") + ". Повторю автоматически."
                        : "Объявлено внешних маршрутов IPv4: \(networks.split(separator: ",").count)"
                    if let count = reply["publicMissingCount"] as? Int, count > 0 {
                        let names = reply["publicMissing"] as? [String] ?? []
                        info += ". Без ответа DNS: \(count) · " + names.joined(separator: ", ") + (count > names.count ? "…" : "")
                    }
                    if phase == .disabled {
                        phase = unavailable ? .waiting : .advertising
                        status = info
                    } else { status += " · " + info }
                }
                if phase == .exit {
                    if self.preferences.object(forKey: "exitStartedAt") == nil {
                        self.preferences.set(Date(), forKey: "exitStartedAt")
                    }
                } else if phase != .waiting || self.preferences.dictionary(forKey: "wifiGatewaySettings")?["exit"] as? Bool != true {
                    self.preferences.removeObject(forKey: "exitStartedAt")
                }
                if phase != .failed { self.appliedGatewayRevision = revision }
                self.preferences.set(phase.rawValue, forKey: "wifiGatewayPhase")
                self.refreshWidget()
                self.gatewayMessage = status
                self.reportRoutes()
            }
        }
    }

    private var localWiFiSubnet: String? {
        guard let preferredInterface else { return nil }
        return connectedNetworks()?.ipv4.first { $0.interface == preferredInterface }?.subnet
    }

    // NWPath identifies the physical interfaces. getifaddrs supplies their actual
    // addresses, including secondary subnets. Host settings are never authoritative.
    private func connectedNetworks() -> (ipv4: [H2TLocalNetwork], ipv6: [String])? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let head = addresses else {
            ethernetBindings.removeAll()
            anonymousWiFiBindings.removeAll()
            return nil
        }
        defer { freeifaddrs(head) }
        var ipv4 = [H2TLocalNetwork]()
        var ipv6 = Set<String>()
        var activeBindings = [String: String]()
        var activeWiFiBindings = [String: String]()
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let address = cursor {
            let info = address.pointee
            cursor = info.ifa_next
            let interface = String(cString: info.ifa_name)
            guard let kind = physicalInterfaces[interface],
                  info.ifa_flags & UInt32(IFF_UP) != 0, info.ifa_flags & UInt32(IFF_RUNNING) != 0,
                  info.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let socket = info.ifa_addr,
                  let maskSocket = info.ifa_netmask else { continue }
            if socket.pointee.sa_family == UInt8(AF_INET6) {
                if let prefix = connectedIPv6Prefix(socket, maskSocket) { ipv6.insert(prefix) }
                continue
            }
            guard socket.pointee.sa_family == UInt8(AF_INET) else { continue }
            let ip = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let mask = maskSocket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let bits = mask.nonzeroBitCount
            guard bits > 0, mask == (UInt32.max << (32 - bits)) else { continue }
            let network = ip & mask
            let octets = [24, 16, 8, 0].map { String((network >> $0) & 255) }
            let subnet = octets.joined(separator: ".") + "/\(bits)"
            guard !ipv4.contains(where: { $0.interface == interface && $0.subnet == subnet }) else { continue }
            var binding = ""
            if kind == "ethernet" {
                let key = "\(interface):\(if_nametoindex(info.ifa_name)):\(ip):\(bits)"
                binding = ethernetBindings[key] ?? UUID().uuidString
                activeBindings[key] = binding
            } else if kind == "wifi", wifiNameChecked, physicalWiFiSSID.isEmpty,
                      physicalInterfaces.values.filter({ $0 == "wifi" }).count == 1 {
                let key = "\(interface):\(if_nametoindex(info.ifa_name)):\(ip):\(bits)"
                binding = anonymousWiFiBindings[key] ?? UUID().uuidString
                activeWiFiBindings[key] = binding
            }
            ipv4.append(H2TLocalNetwork(kind: kind, interface: interface,
                                        ssid: kind == "wifi" ? physicalWiFiSSID : "",
                                        subnet: subnet, binding: binding))
        }
        ethernetBindings = activeBindings
        anonymousWiFiBindings = activeWiFiBindings
        return (ipv4.sorted { $0.id < $1.id }, ipv6.sorted())
    }

    // Include on-link IPv6 ranges in the local exclusions of an internet exit.
    // No IPv6 LAN route is advertised by this version.
    private func connectedIPv6Prefix(_ address: UnsafeMutablePointer<sockaddr>,
                                     _ netmask: UnsafeMutablePointer<sockaddr>) -> String? {
        var ip = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        let mask = netmask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        let maskBytes = withUnsafeBytes(of: mask) { Array($0) }
        let bits = maskBytes.reduce(0) { $0 + $1.nonzeroBitCount }
        guard bits > 0 else { return nil }
        let valid = withUnsafeMutableBytes(of: &ip) { bytes -> Bool in
            guard bytes[0] & 0xe0 == 0x20 || bytes[0] & 0xfe == 0xfc else { return false }
            for index in maskBytes.indices {
                let count = min(8, max(0, bits - index * 8))
                guard maskBytes[index] == (UInt8.max << (8 - count)) else { return false }
                bytes[index] &= maskBytes[index]
            }
            return true
        }
        guard valid else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &ip, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer) + "/\(bits)"
    }

    private func profileError(_ reason: String) {
        preferences.set(reason, forKey: "profileStatus")
        if startupIP != nil { failStartup(h2tError(reason)) }
    }

    // Lack of a complete profile snapshot must not pin the last selected
    // router's public sites, even when both status queries failed together.
    private func interruptedProfile(_ reason: String, ip: String, token: Int) {
        guard startupIP == nil, !preferences.bool(forKey: "fullTunnel"),
              !currentReceive.legacyAll, !appliedSites.isEmpty || appliedIncoming.contains(where: H2TWiFiRoutes.isPublicSite) else {
            policyChanging = false
            profileError(reason)
            return
        }
        let retained = currentReceive.routes(confirmed: nil, installed: appliedIncoming,
                                             local: connectedNetworks()?.ipv4.map(\.subnet) ?? [], jit: localJITEnabled)
        let settings = managedSettings(ipv4: ip, fullTunnel: false, incoming: retained)
        setTunnelNetworkSettings(settings) { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.profileMayApply(token) else { return }
                self.policyChanging = false
                self.incomingNeedsRefresh = true
                if error == nil { self.appliedIncoming = retained; self.appliedSites = [] }
                self.reportRoutes()
                self.profileError(error == nil ? reason : "Не удалось снять публичные маршруты. Повторю проверку.")
                self.retryProfile(after: 3)
            }
        }
    }

    private func applyNetworkProfile(_ network: H2TProfileNetwork) {
        let token = generation
        guard profileMayApply(token) else { return }
        guard !policyChanging, !recoveryInFlight else { retryProfile(); return }
        let ip = startupIP ?? preferences.string(forKey: "tunnelIP") ?? ""
        guard !ip.isEmpty else { return }
        let gateway = gatewayRequest(for: network, defaults: preferences)
        let runAsExit = gateway.exit
        if !runAsExit { updateWiFiGateway(for: network) }
        var doc: H2TProfileDocument
        do { doc = try H2TProfileDocument.load(from: preferences) }
        catch { profileError("Не удалось загрузить профили сети: " + error.localizedDescription); return }
        let ssid: String?
        if case .wifi(let name) = network { ssid = name } else { ssid = nil }
        preferences.set(ssid ?? "", forKey: "networkSSID")
        preferences.set(network.key, forKey: "profileNetworkKey")
        if let item = doc.override, let key = item.networkKey, key != network.key {
            // An unreadable SSID alone cannot prove that a Wi-Fi override ended.
            // Keep it effective while the Wi-Fi interface remains ambiguous.
            if network == .wifi(nil) && key.hasPrefix("wifi:") {
                doc.override?.networkKey = network.key
            } else {
                preferences.set(item.id, forKey: H2TProfileDocument.expiredOverrideKey)
                doc.override = nil
            }
        }
        let configured = doc.selection(for: network)
        let selected = runAsExit
            ? H2TProfileSelection(name: configured.name, reason: "Этот iPhone работает как Exit Node",
                                  route: H2TProfileRoute(networkDNS: configured.route.networkDNS))
            : configured
        let revision = doc.revision
        let lookup = policyLookup
        preferences.set(selected.name, forKey: "profileRequestedName")
        preferences.set(revision.uuidString, forKey: "profileRequestedRevision")
        let starting = startupIP != nil
        let currentID = preferences.string(forKey: "activeExitNodeID") ?? ""

        // A split profile may change while DNS and the selected exit stay unchanged.
        let receivePolicy = gateway.receive
        currentReceive = receivePolicy
        let accepting = receivePolicy.enabled
        let local = connectedNetworks()?.ipv4.map(\.subnet)
        let exclusions = local?.joined(separator: ",") ?? ""
        if !starting, !accepting, appliedIncoming.isEmpty, appliedSites.isEmpty, selected.route.exitID == nil, currentID.isEmpty, !profileNeedsReconcile,
           selected.route.networkDNS == useNetworkDNSInSplitTunnel {
            incomingNeedsRefresh = false
            acknowledge(selected, revision: revision, exitID: "", lan: false, dns: selected.route.networkDNS, listPin: gateway.listPin)
            if runAsExit { updateWiFiGateway(for: network) }
            return
        }
        policyChanging = true
        profileQueue.async {
            let routes = accepting && local != nil
                ? self.bridgeRecovery("incomingRoutes", gatewayLAN: exclusions, receive: receivePolicy) : [:]
            let data = self.bridgeRecovery("profileStatus")
            DispatchQueue.main.async {
                guard self.profileMayApply(token) else { return }
                guard self.profileCurrent(lookup, revision) else { self.policyChanging = false; self.retryProfile(); return }
                guard let snapshot = data["snapshot"] as? [String: Any], data["ok"] as? Bool == true,
                      let engineID = snapshot["exitNodeID"] as? String else {
                    self.interruptedProfile("Не удалось определить действующий маршрут VPN.", ip: ip, token: token)
                    return
                }
                let devices = snapshot["devices"] as? [[String: Any]] ?? []
                let exits = devices.filter {
                    $0["exitNodeOption"] as? Bool == true && $0["self"] as? Bool != true
                }
                let available = exits.compactMap { $0["id"] as? String }
                let online = exits.filter { $0["online"] as? Bool == true }.compactMap { $0["id"] as? String }
                guard let target = selected.route.selectedExit(current: engineID, available: available, online: online) else {
                    self.preferences.set(true, forKey: "profileExitUnavailable")
                    self.interruptedProfile("Узел выхода для профиля «\(selected.name)» недоступен.", ip: ip, token: token)
                    return
                }
                if starting { self.captureDNS(snapshot) }
                let lan = !target.isEmpty && selected.route.allowLAN
                let dns = target.isEmpty && selected.route.networkDNS
                var confirmed = routes["ok"] as? Bool == true ? routes["incomingRoutes"] as? [String] : nil
                var sourceVerified = false
                if receivePolicy.usesExternal {
                    let ownerMatches = devices.contains { $0["self"] as? Bool == true && $0["id"] as? String == receivePolicy.ownerID }
                    // The bridge independently checks each source against its current primary routes.
                    let sourceOnline = devices.contains { device in
                        guard let id = device["id"] as? String else { return false }
                        return device["self"] as? Bool == false && receivePolicy.monitoredIDs.contains(id) && device["online"] as? Bool == true
                    }
                    sourceVerified = ownerMatches && sourceOnline
                    if !sourceVerified { confirmed = confirmed?.filter(H2TWiFiRoutes.isPrivateLAN) }
                }
                let receive = accepting && target.isEmpty
                self.incomingNeedsRefresh = receive && confirmed == nil
                let incoming = receive ? receivePolicy.routes(confirmed: confirmed, installed: self.appliedIncoming,
                                                               local: local ?? [], jit: self.localJITEnabled) : []
                let syncing = receive && confirmed != nil && receivePolicy.usesExternal && !receivePolicy.siteKeys.isEmpty
                let sites = syncing && sourceVerified ? (routes["siteDomains"] as? [String] ?? []) : []
                self.siteStatus = syncing ? receivePolicy.catalogStatus(routes, roots: sites.count, verified: sourceVerified) : ""
                self.reportRoutes()
                let sameProfile = !starting && !self.profileNeedsReconcile && currentID == target && engineID == target
                    && lan == self.allowLocalNetwork && dns == self.useNetworkDNSInSplitTunnel
                if sameProfile, sites == self.appliedSites,
                   incoming == self.appliedIncoming ||
                   H2TWiFiRoutes.networkCover(incoming) == H2TWiFiRoutes.networkCover(self.appliedIncoming) {
                    self.appliedIncoming = incoming
                    self.policyChanging = false
                    self.acknowledge(selected, revision: revision, exitID: target, lan: lan, dns: dns, listPin: gateway.listPin)
                    if runAsExit { self.updateWiFiGateway(for: network) }
                    return
                }

                self.profileQueue.async {
                    // This operation may have waited on another bridge call.
                    let valid = DispatchQueue.main.sync {
                        self.profileMayApply(token) && self.profileCurrent(lookup, revision)
                    }
                    let changedEngine = target != engineID
                    let accepted = valid && (!changedEngine || self.setEngineExit(target))
                    DispatchQueue.main.async {
                        guard self.profileMayApply(token) else { return }
                        guard accepted else {
                            self.policyChanging = false
                            if !valid { self.retryProfile(); return }
                            self.profileError("Не удалось выбрать указанный узел выхода.")
                            return
                        }
                        guard self.profileCurrent(lookup, revision) else {
                            self.undoProfile(engineID, needed: changedEngine, token: token, failure: nil)
                            return
                        }
                        let settings = self.managedSettings(ipv4: ip, fullTunnel: !target.isEmpty,
                                                            lan: lan, networkDNS: dns, incoming: incoming, siteDomains: sites)
                        self.setTunnelNetworkSettings(settings) { error in
                            DispatchQueue.main.async {
                                guard self.profileMayApply(token) else { return }
                                if let error {
                                    self.undoProfile(engineID, needed: changedEngine, token: token,
                                                     failure: "iOS отклонила профиль: " + error.localizedDescription)
                                    return
                                }
                                self.policyChanging = false
                                self.appliedIncoming = incoming
                                self.appliedSites = sites
                                self.reportRoutes()
                                self.profileNeedsReconcile = false
                                self.acknowledge(selected, revision: revision, exitID: target, lan: lan, dns: dns, listPin: gateway.listPin)
                                if !self.profileCurrent(lookup, revision) {
                                    self.retryProfile()
                                } else if starting {
                                    self.finishProfileStartup(ip: ip)
                                } else {
                                    if runAsExit { self.updateWiFiGateway(for: network) }
                                    if sameProfile {
                                        // Only the split data changed. Do not mark the VPN as
                                        // reconnecting or restart healthy connectivity probes.
                                        self.recordTunnelEvent("Обновлены маршруты · IPv4 \(incoming.count) · доменов \(sites.count)")
                                    } else {
                                        self.recoveryRouteChanged()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func profileCurrent(_ lookup: Int, _ revision: UUID) -> Bool {
        guard policyLookup == lookup, profileInterface != nil,
              let doc = try? H2TProfileDocument.load(from: preferences) else { return false }
        return revision == doc.revision
    }

    private func setEngineExit(_ id: String) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: ["action": "profileExit", "value": id]),
              let command = String(data: data, encoding: .utf8) else { return false }
        return command.withCString { c in
            guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: c)) else { return false }
            defer { H2TFreeCString(result) }
            guard let data = String(cString: result).data(using: .utf8),
                  let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return reply["ok"] as? Bool == true
        }
    }

    private func undoProfile(_ oldID: String, needed: Bool, token: Int, failure: String?) {
        profileQueue.async {
            let valid = DispatchQueue.main.sync { self.profileMayApply(token) }
            let restored = valid && (!needed || self.setEngineExit(oldID))
            DispatchQueue.main.async {
                guard self.generation == token else { return }
                self.policyChanging = false
                guard self.profileMayApply(token) else { return }
                if !restored {
                    self.profileNeedsReconcile = true
                    self.profileError("Не удалось восстановить профиль. Проверьте маршрут.")
                } else if let failure {
                    self.profileNeedsReconcile = true
                    self.profileError(failure)
                } else { self.retryProfile() }
            }
        }
    }

    private func acknowledge(_ selection: H2TProfileSelection, revision: UUID, exitID: String, lan: Bool, dns: Bool,
                             listPin: H2TListPin?) {
        appliedList = listPin
        allowLocalNetwork = lan
        useNetworkDNSInSplitTunnel = dns
        preferences.set(exitID, forKey: "activeExitNodeID")
        preferences.set(!exitID.isEmpty, forKey: "fullTunnel")
        refreshWidget()
        reportRoutes()
        preferences.set(lan, forKey: "allowLocalNetworkActive")
        preferences.set(dns, forKey: "useNetworkDNSInSplitTunnelActive")
        preferences.set(selection.name, forKey: "profileAppliedName")
        preferences.set(selection.reason, forKey: "profileAppliedReason")
        preferences.set(revision.uuidString, forKey: "profileAppliedRevision")
        preferences.set(false, forKey: "profileExitUnavailable")
        preferences.set("", forKey: "profileStatus")
    }

    private func finishProfileStartup(ip: String) {
        startupIP = nil
        startupPathMonitor?.cancel()
        startupPathMonitor = nil
        packetPump = H2TPacketFlowPump(flow: packetFlow,
            localJIT: localJITEnabled ? H2TLocalJIT(tailnetIPv4: ip) : nil)
        preferences.set(localJITEnabled, forKey: "localJITActive")
        packetPump?.start()
        recordTunnelEvent("VPN подключён · принято маршрутов \(appliedIncoming.count) · доменов \(appliedSites.count)")
        publish("connected", ip: ip)
        startPolicyMonitoring()
        let callback = startupCompletion
        startupCompletion = nil
        callback?(nil)
    }

    // All recovery state belongs to the main queue. Blocking bridge work runs
    // on one serial queue; epochs discard results from an older network/route.
    private func setRecoveryStatus(_ status: String, event: String? = nil) {
        preferences.set(status, forKey: "recoveryStatus")
        if let event { recordTunnelEvent(event) }
    }

    private func sampleIncident(_ reason: String?) {
        guard let change = watch.sample(reason, now: uptime) else { return }
        defer { refreshWidget() }
        switch change {
        case .began(let text):
            preferences.set(true, forKey: "networkWarning")
            preferences.set(preferences.integer(forKey: "incidentCount") + 1, forKey: "incidentCount")
            recordTunnelEvent("Длительный сбой · \(text)")
            let now = Date().timeIntervalSince1970
            let last = preferences.double(forKey: "lastNetworkAlert")
            guard (now < last || now - last >= 900), ZHSWidgetStore.alertsEnabled else { return }
            preferences.set(now, forKey: "lastNetworkAlert")
            Task {
                let content = UNMutableNotificationContent()
                content.title = "ZHeadscale"
                content.body = text
                let request = UNNotificationRequest(identifier: "ZHeadscale.connection", content: content, trigger: nil)
                try? await UNUserNotificationCenter.current().add(request)
            }
        case .ended(let seconds):
            preferences.set(false, forKey: "networkWarning")
            preferences.set(seconds, forKey: "lastIncidentSeconds")
            recordTunnelEvent("Связь восстановлена · сбой длился \(seconds) с")
        }
    }

    private func recordTunnelEvent(_ event: String) {
        let formatter = ISO8601DateFormatter()
        var events = preferences.stringArray(forKey: "recoveryEvents") ?? []
        events.append("\(formatter.string(from: Date())) · \(event)")
        preferences.set(Array(events.suffix(40)), forKey: "recoveryEvents")
    }

    private func observeMemoryPressure() {
        pressureMonitor?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        let token = generation
        source.setEventHandler { [weak self] in
            guard let self, self.generation == token, let pressure = self.pressureMonitor else { return }
            let critical = pressure.data.contains(.critical)
            if self.uptime - self.lastPressureTrim < (critical ? 5 : 30) { return }
            self.lastPressureTrim = self.uptime
            self.recordTunnelEvent(critical ? "iOS сообщает о критической нехватке памяти" : "Предупреждение iOS о нехватке памяти")
            self.lifecycleQueue.async { H2TTrimMemory() }
        }
        pressureMonitor = source
        source.resume()
    }

    private var recoveryAllowed: Bool {
        !recoveryStopped && preferences.string(forKey: "tunnelState") == "connected"
    }

    private func networkPathChanged(available: Bool, signature: String) {
        guard recoveryAllowed, signature != pathSignature else { return }
        pathSignature = signature
        pathAvailable = available
        recoveryEpoch += 1
        policyLookup += 1
        recoveryWork?.cancel()
        if available {
            setRecoveryStatus("Проверяю соединение", event: "Сеть доступна · \(pathClass). Проверяю соединение.")
            scheduleRecovery(after: 4, refresh: false)
        } else {
            manualRepairPending = false
            preferences.removeObject(forKey: "recoveryNextCheck")
            if degradationStarted == nil { degradationStarted = uptime }
            sampleIncident("Нет подключения к сети")
            setRecoveryStatus("Ожидаю сеть", event: "Сеть недоступна")
        }
    }

    private func recoveryRouteChanged() {
        recoveryEpoch += 1
        guard recoveryAllowed, pathAvailable else { return }
        setRecoveryStatus("Проверяю соединение", event: fullExit ? "Маршрут через узел выхода применён" : "Маршрут с прямым интернетом применён")
        scheduleRecovery(after: 2, refresh: false)
    }

    private var fullExit: Bool { preferences.bool(forKey: "fullTunnel") }

    private func scheduleRecovery(after delay: TimeInterval, refresh: Bool) {
        guard recoveryAllowed, pathAvailable else { return }
        manualRepairPending = manualRepairPending || refresh
        recoveryWork?.cancel()
        let token = generation
        let epoch = recoveryEpoch
        let wait = manualRepairPending ? min(2, delay) : delay
        preferences.set(Date().addingTimeInterval(wait), forKey: "recoveryNextCheck")
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.recoveryEpoch == epoch,
                  self.recoveryAllowed, self.pathAvailable else { return }
            if self.policyChanging || self.recoveryInFlight {
                self.scheduleRecovery(after: 2, refresh: false)
                return
            }
            self.preferences.removeObject(forKey: "recoveryNextCheck")
            let manual = self.manualRepairPending
            self.manualRepairPending = false
            if manual && self.recoveryPolicy.manualRefresh(now: self.uptime) {
                self.performRecovery(reconnect: false)
            } else {
                self.runHealthCheck()
            }
        }
        recoveryWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: item)
    }

    private func bridgeRecovery(_ action: String, value: String = "", exitID: String = "",
                                gatewayExit: Bool = false, gatewayLAN: String = "", gatewayPublic: String = "",
                                gatewayInterface: String = "", receive: H2TReceivePolicy = H2TReceivePolicy(), siteLists: [String: [String]] = [:]) -> [String: Any] {
        let payload: [String: Any] = ["action": action, "value": value, "exitID": exitID,
                                      "gatewayExit": gatewayExit, "gatewayLAN": gatewayLAN, "gatewayPublic": gatewayPublic,
                                      "gatewayInterface": gatewayInterface, "acceptRoutes": receive.legacyAll,
                                      "acceptLAN": receive.lan, "routeSources": receive.sourceIDs,
                                      "routeOwnerID": receive.ownerID, "siteKeys": receive.siteKeys, "siteBackups": receive.standby,
                                      "siteReaders": receive.readers, "siteLists": siteLists]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let request = String(data: data, encoding: .utf8) else { return [:] }
        return request.withCString { raw in
            guard let result = H2TManageJSON(UnsafeMutablePointer(mutating: raw)) else { return [:] }
            defer { H2TFreeCString(result) }
            guard let bytes = String(cString: result).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [:] }
            return object
        }
    }

    private func runHealthCheck() {
        guard recoveryAllowed, pathAvailable, !recoveryInFlight, !policyChanging else { return }
        recoveryInFlight = true
        recoveryOperation += 1
        let operation = recoveryOperation
        let epoch = recoveryEpoch
        let token = generation
        let cellular = pathClass == "Мобильная сеть"
        let light = lightProbe
        let mode = (cellular ? "cellular" : "wifi") + (light ? "-light" : recoveryPolicy.failures > 0 ? "-confirm" : "")
        let exitID = preferences.string(forKey: "activeExitNodeID") ?? ""
        recoveryQueue.async {
            let reply = self.bridgeRecovery("health", value: mode, exitID: exitID)
            DispatchQueue.main.async {
                guard operation == self.recoveryOperation else { return }
                self.recoveryInFlight = false
                guard token == self.generation, self.recoveryAllowed, self.pathAvailable else { return }
                guard epoch == self.recoveryEpoch else {
                    if self.preferences.object(forKey: "recoveryNextCheck") == nil {
                        self.scheduleRecovery(after: 2, refresh: false)
                    }
                    return
                }
                let health = H2THealthEvidence(reply, light: light)
                let recentInbound = self.packetPump?.hasRecentInbound(now: self.uptime) == true
                let hostOK = self.hostObservation.map { $0.ok && self.uptime - $0.time < 12 } ?? false
                let hostFailed = self.hostObservation.map { !$0.ok && self.uptime - $0.time < 45 } ?? false
                let outcome = self.recoveryPolicy.observe(health, exit: self.fullExit, recentInbound: recentInbound,
                    hostOK: hostOK, hostFailed: hostFailed, cellular: cellular, lowPower: self.lowData || ProcessInfo.processInfo.isLowPowerModeEnabled,
                    uptime: self.uptime, wall: Date().timeIntervalSince1970)
                self.preferences.set(Date(), forKey: "recoveryCheckedAt")
                self.preferences.set(health?.summary ?? "Состояние VPN недоступно", forKey: "recoveryLastCheck")
                self.preferences.set(outcome.exitUnavailable, forKey: "recoveryExitUnavailable")
                self.lightProbe = outcome.lightNext
                var event: String?
                if outcome.healthy {
                    self.preferences.set(Date(), forKey: "recoveryLastSuccess")
                    if let started = self.degradationStarted {
                        event = "Соединение проверено за \(Int(self.uptime - started)) с"
                        self.degradationStarted = nil
                    }
                } else {
                    if self.degradationStarted == nil { self.degradationStarted = self.uptime }
                    if self.lastGoodStatus != outcome.status {
                        event = "\(self.pathClass) · \(self.fullExit ? "через узел выхода" : "прямой интернет") · \(outcome.status)"
                    }
                }
                self.lastGoodStatus = outcome.status
                self.setRecoveryStatus(outcome.status, event: event)
                if outcome.exitUnavailable {
                    self.sampleIncident("Узел выхода недоступен")
                } else if outcome.healthy || (health?.named == "ok" && !hostFailed) {
                    // A cloud-only tailnet may have no peer available for a
                    // full tunnel health check. DNS/HTTPS is still back.
                    self.sampleIncident(nil)
                } else if let health, health.complete, !hostOK, !recentInbound {
                    if health.named == "dnsFailed" { self.sampleIncident("Не удаётся получить ответ DNS") }
                    else if !health.internet && health.named == "failed" { self.sampleIncident("Нет ответа из интернета") }
                }
                switch outcome.action {
                case .none: self.scheduleRecovery(after: outcome.delay, refresh: false)
                case .refresh: self.performRecovery(reconnect: false)
                case .reconnect:
                    self.preferences.set(self.recoveryPolicy.reconnects, forKey: "recoveryReconnects")
                    self.performRecovery(reconnect: true)
                }
            }
        }
    }

    private func performRecovery(reconnect: Bool) {
        guard recoveryAllowed, pathAvailable, !recoveryInFlight, !policyChanging else { return }
        recoveryInFlight = true
        recoveryOperation += 1
        let token = generation
        let epoch = recoveryEpoch
        let operation = recoveryOperation
        reasserting = reconnect
        setRecoveryStatus(reconnect ? "Переподключаю VPN" : "Обновляю соединения туннеля",
                          event: reconnect ? "Переподключаю VPN после сбоя туннеля" : "Обновляю сетевые соединения VPN")
        recoveryQueue.async {
            // A queued repair must not touch an engine that has paused, stopped
            // or moved to a different path/profile since the decision.
            let valid = DispatchQueue.main.sync {
                token == self.generation && operation == self.recoveryOperation && epoch == self.recoveryEpoch
                    && self.recoveryAllowed && self.pathAvailable && !self.policyChanging
            }
            let ok = valid && self.bridgeRecovery(reconnect ? "reconnect" : "rebind")["ok"] as? Bool == true
            DispatchQueue.main.async {
                guard operation == self.recoveryOperation else { return }
                self.recoveryInFlight = false
                self.reasserting = false
                guard token == self.generation, epoch == self.recoveryEpoch,
                      self.recoveryAllowed, self.pathAvailable else { return }
                self.lightProbe = false
                self.setRecoveryStatus("Проверяю соединение", event: valid && !ok ? "Восстановление ещё не завершено" : nil)
                self.scheduleRecovery(after: 4, refresh: false)
                self.checkNetworkPolicy()
            }
        }
    }

    override func wake() {
        DispatchQueue.main.async {
            guard self.recoveryAllowed, self.pathAvailable else { return }
            self.anonymousWiFiBindings.removeAll()
            // The same adapter may have roamed to another Wi-Fi during sleep.
            // Revalidate public DNS before forwarding, even without a LAN share.
            if self.lastGateway?.hasAdvertisements == true {
                self.suspendWiFiGateway()
                self.physicalWiFiSSID = ""
                self.checkNetworkPolicy()
            } else if self.lastGateway?.receive.enabled == true || !self.appliedIncoming.isEmpty {
                self.checkNetworkPolicy()
            }
            self.setRecoveryStatus("Проверяю соединение", event: "iPhone вышел из сна. Проверяю соединение.")
            self.scheduleRecovery(after: 3, refresh: false)
        }
    }

    private func replyData(ok: Bool, error: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["ok": ok, "error": error])
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        // Serialize state and completion handlers on the main queue.
        DispatchQueue.main.async {
            self.beginStartup(options: options, completionHandler: completionHandler)
        }
    }

    private func beginStartup(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        guard startupCompletion == nil else {
            completionHandler(h2tError("VPN уже запускается"))
            return
        }
        guard packetPump == nil else {
            completionHandler(h2tError("VPN уже подключён"))
            return
        }
        ZHSWidgetStore.recordStop(nil)
        startupSender = H2TStartupSender(options: options)
        func reject(_ error: Error) {
            publish("error", error: error.localizedDescription)
            completionHandler(error)
        }
        guard let protocolConfig = protocolConfiguration as? NETunnelProviderProtocol,
              let providerConfig = protocolConfig.providerConfiguration,
              let configured = providerConfig["controlURL"] as? String,
              let controlURL = H2TServerAddress.normalize(configured) else {
            reject(h2tError("В профиле VPN не указан действительный HTTPS-адрес Headscale."))
            return
        }
        let hostname = (providerConfig["hostname"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? "head-to-tail-ios"

        // Keep the existing identity on its original server, with an independent
        // state directory for each additional server.
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                             in: .userDomainMask)[0]
        let previousServer = providerConfig["legacyControlURL"] as? String
        let stateDir = stateDirectory(for: controlURL, previous: previousServer, base: base)
        do {
            try FileManager.default.createDirectory(at: stateDir,
                                                    withIntermediateDirectories: true)
            H2TServerAddress.activatePreferences(for: controlURL, previous: previousServer, defaults: preferences)
            if let payload = providerConfig[H2TVPNPreferences.configurationKey] as? Data {
                let selected = try PropertyListDecoder().decode(H2TVPNPreferences.self, from: payload)
                try selected.install(in: preferences)
            }
        } catch {
            reject(error)
            return
        }

        localJITEnabled = preferences.bool(forKey: "localJITEnabled")
        allowLocalNetwork = preferences.bool(forKey: "allowLocalNetwork")
        useNetworkDNSInSplitTunnel = preferences.bool(forKey: "useNetworkDNSInSplitTunnel")
        preferences.set(false, forKey: "fullTunnel")
        preferences.set("", forKey: "activeExitNodeID")
        runtimeServer = controlURL
        if preferences.bool(forKey: "tunnelSessionOpen") {
            recordTunnelEvent("Предыдущий сеанс VPN завершился без уведомления iOS об остановке")
        }
        preferences.set(0, forKey: "incidentCount")
        preferences.removeObject(forKey: "lastIncidentSeconds")
        preferences.removeObject(forKey: "networkWarning")
        preferences.set(true, forKey: "tunnelSessionOpen")
        publish("starting")
        generation += 1
        observeMemoryPressure()
        let controlGeneration = generation
        controlChannel = nil
        if let pairing = providerConfig[H2TControlChannel.configurationKey] as? Data, pairing.count == 32 {
            controlChannel = H2TControlChannel.Listener(secret: pairing) { [weak self] data, complete in
                DispatchQueue.main.async {
                    guard let self, self.generation == controlGeneration, self.controlChannel != nil else {
                        complete(nil)
                        return
                    }
                    self.handleAppMessage(data, completionHandler: complete)
                }
            }
        }
        suspendWiFiGateway()
        physicalInterfaces.removeAll()
        preferredInterface = nil
        ethernetBindings.removeAll()
        anonymousWiFiBindings.removeAll()
        wifiNameChecked = false
        physicalWiFiSSID = ""
        let token = generation
        startupCompletion = completionHandler
        startupIP = nil
        profileInterface = nil
        unknownSSIDSince = nil
        profileNeedsReconcile = true
        for key in ["profileStatus", "profileRequestedName", "profileRequestedRevision", "profileAppliedName",
                    "profileAppliedReason", "profileAppliedRevision", "profileNetworkKey", "profileExitUnavailable"] {
            preferences.removeObject(forKey: key)
        }
        let initialMonitor = NWPathMonitor()
        initialMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self, self.generation == token, self.startupCompletion != nil else { return }
                self.observeProfilePath(path)
                if self.startupIP != nil { self.checkNetworkPolicy() }
            }
        }
        startupPathMonitor = initialMonitor
        initialMonitor.start(queue: DispatchQueue.global(qos: .utility))
        let startupTimeout: TimeInterval = 90
        startupDeadline = uptime + startupTimeout
        // Polling ends when the engine reports an IP. Keep the deadline active
        // while waiting for asynchronous profile and iOS settings callbacks.
        DispatchQueue.main.asyncAfter(deadline: .now() + startupTimeout) { [weak self] in
            guard let self, self.generation == token, self.startupCompletion != nil else { return }
            let reason = self.startupIP == nil
                ? "Сервер не завершил подключение вовремя. Проверьте регистрацию устройства."
                : "Профиль сети не применился вовремя."
            self.failStartup(h2tError(reason))
        }
        let path = stateDir.path
        let key = (options?["headscaleAuthKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lifecycleQueue.async {
            let result = controlURL.withCString { control in
                hostname.withCString { host in
                    path.withCString { state in
                        key.withCString { auth in
                            H2TStartAsync(
                                UnsafeMutablePointer(mutating: control),
                                UnsafeMutablePointer(mutating: host),
                                UnsafeMutablePointer(mutating: state),
                                key.isEmpty ? nil : UnsafeMutablePointer(mutating: auth))
                        }
                    }
                }
            }
            DispatchQueue.main.async {
                guard token == self.generation, self.startupCompletion != nil else { return }
                if result != 0 {
                    self.failStartup(h2tError("Не удалось запустить VPN. Код \(result)."))
                } else {
                    self.pollConnection(token: token)
                }
            }
        }
    }

    private func stateDirectory(for address: String, previous: String?, base: URL) -> URL {
        let legacy = base.appendingPathComponent("HeadToTailNode", isDirectory: true)
        if FileManager.default.fileExists(atPath: legacy.path) {
            let owner = preferences.string(forKey: "legacyHeadscaleStateAddress")
                ?? previous.flatMap(H2TServerAddress.normalize) ?? address
            preferences.set(owner, forKey: "legacyHeadscaleStateAddress")
            if owner == address { return legacy }
        }
        let identifier = SHA256.hash(data: Data(address.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return base.appendingPathComponent("ZHeadscaleServers", isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
    }

    private func pollConnection(token: Int) {
        guard token == generation, startupCompletion != nil else { return }
        guard uptime < startupDeadline else {
            failStartup(h2tError("Сервер не завершил подключение вовремя. Проверьте регистрацию устройства."))
            return
        }
        guard let ptr = H2TStatusJSON() else {
            failStartup(h2tError("Не удалось прочитать состояние VPN"))
            return
        }
        let rawStatus = String(cString: ptr)
        H2TFreeCString(ptr)
        guard let bytes = rawStatus.data(using: .utf8),
              let status = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let state = status["state"] as? String else {
            failStartup(h2tError("Расширение VPN вернуло неизвестное состояние"))
            return
        }

        if state == "starting", let authURL = status["authURL"] as? String,
           !authURL.isEmpty {
            if pendingRegistrationURL == authURL {
                // Retry the startup datagram without rewriting unchanged state.
                startupSender?.send(H2TStartupEvent(phase: .registration, message: authURL))
            } else {
                publish("awaiting-registration", registrationURL: authURL)
            }
        }
        if state == "error" {
            failStartup(h2tError((status["error"] as? String) ?? "Не удалось подключиться к Headscale"))
            return
        }
        if state == "connected" {
            guard let ips = status["ips"] as? [String],
                  let ipv4 = ips.first(where: { $0.contains(".") }) else {
                failStartup(h2tError("Сервер подключён, но IPv4-адрес устройства в сети Headscale не выдан"))
                return
            }
            startupIP = ipv4
            checkNetworkPolicy()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.pollConnection(token: token)
        }
    }

    private func failStartup(_ error: Error) {
        recordTunnelEvent("Ошибка запуска VPN")
        publish("error", error: error.localizedDescription)
        generation += 1
        suspendWiFiGateway()
        stopPolicyMonitoring()
        packetPump?.stop()
        packetPump = nil
        let callback = startupCompletion
        startupCompletion = nil
        lifecycleQueue.async {
            H2TStop()
            DispatchQueue.main.async { callback?(error) }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.generation += 1
            self.suspendWiFiGateway()
            ZHSWidgetStore.recordStop(.init(date: Date(), reason: reason.rawValue,
                                             warning: self.preferences.bool(forKey: "networkWarning"),
                                             exitUnavailable: self.preferences.bool(forKey: "recoveryExitUnavailable"),
                                             incidents: self.preferences.integer(forKey: "incidentCount"),
                                             lastSuccess: self.preferences.object(forKey: "recoveryLastSuccess") as? Date))
            self.preferences.set("VPN отключён", forKey: "wifiGatewayStatus")
            self.recordTunnelEvent("iOS остановила VPN · \(String(describing: reason)) · код \(reason.rawValue)")
            self.publish("stopped")
            self.stopPolicyMonitoring()
            self.packetPump?.stop()
            self.packetPump = nil
            let startup = self.startupCompletion
            self.startupCompletion = nil
            startup?(h2tError("VPN отключился во время запуска"))
            self.lifecycleQueue.async {
                H2TStop()
                completionHandler()
            }
        }
    }
}

private func h2tError(_ message: String) -> NSError {
    NSError(domain: "dev.headtotail.tunnel", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
}

// Packet transport between iOS and the running Go userspace engine.
// has completed Headscale authentication and applied tunnel settings.
private final class H2TPacketFlowPump {
    private let flow: NEPacketTunnelFlow
    private let localJIT: H2TLocalJIT?
    private let readerQueue = DispatchQueue(label: "dev.headtotail.native-packet-reader", qos: .userInitiated)
    private let lock = NSLock()
    private var forwarding = false
    private let mtu = 1280
    private var dropped = 0

    // Throttle logs if the device is sending faster than WireGuard can drain.
    private func recordDrop(_ count: Int = 1) {
        lock.lock()
        let old = dropped
        dropped += count
        let total = dropped
        lock.unlock()
        if old == 0 || old / 1024 != total / 1024 {
            NSLog("ZHeadscale: пакетов не передано за сеанс %ld", total)
        }
    }
    private var lastInbound = -Double.infinity

    func hasRecentInbound(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return now - lastInbound <= 10
    }

    private var rxBytes: Int64 = 0
    private var txBytes: Int64 = 0

    init(flow: NEPacketTunnelFlow, localJIT: H2TLocalJIT?) {
        self.flow = flow
        self.localJIT = localJIT
    }

    // Record payload bytes crossing the iOS Packet Tunnel, rather than
    // relying on peer status fields which can remain zero for this custom TUN.
    private func recordTraffic(received: Int64 = 0, sent: Int64 = 0) {
        lock.lock()
        if received > 0 { lastInbound = ProcessInfo.processInfo.systemUptime }
        rxBytes += received
        txBytes += sent
        lock.unlock()
    }

    // Sample both counters together only when the app requests a report.
    // A replacement pump starts at zero and cannot inherit an old timer tick.
    func trafficSnapshot() -> (received: Int64, sent: Int64) {
        lock.lock()
        defer { lock.unlock() }
        return (rxBytes, txBytes)
    }

    private var isForwarding: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forwarding
    }

    func start() {
        lock.lock()
        guard !forwarding else { lock.unlock(); return }
        forwarding = true
        lock.unlock()
        receiveFromSystem()
        readerQueue.async { [weak self] in
            self?.sendToSystem()
        }
    }

    func stop() {
        lock.lock()
        forwarding = false
        lock.unlock()
    }

    // iOS -> WireGuard engine. Each readPackets call fires once; rearm it.
    private func receiveFromSystem() {
        guard isForwarding else { return }
        flow.readPackets { [weak self] packets, families in
            guard let self = self, self.isForwarding else { return }
            for (packet, family) in zip(packets, families) {
                guard packet.count <= self.mtu, let first = packet.first else { continue }
                let familyNumber = family.int32Value
                let version = first >> 4
                guard (familyNumber == AF_INET && version == 4) ||
                      (familyNumber == AF_INET6 && version == 6) else { continue }
                if let jit = self.localJIT, familyNumber == AF_INET,
                   H2TLocalJIT.isLocalPeer(packet, at: 16) {
                    if let reply = jit.reflectedPacket(packet), self.isForwarding {
                        self.flow.writePackets([reply], withProtocols: [family])
                    }
                    continue
                }
                packet.withUnsafeBytes { bytes in
                    guard let address = bytes.baseAddress else { return }
                    let result = H2TInjectPacket(
                        UnsafeMutableRawPointer(mutating: address), Int32(packet.count))
                    if result == 0 {
                        self.recordTraffic(sent: Int64(packet.count))
                    } else {
                        self.recordDrop()
                    }
                }
            }
            self.receiveFromSystem()
        }
    }

    // Sleep until the first packet or engine shutdown. Read only the packets
    // already queued, so interactive traffic never waits for a full batch.
    private func sendToSystem() {
        let slots = 16
        let capacity = slots * mtu
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 8)
        let sizes = UnsafeMutablePointer<Int32>.allocate(capacity: slots)
        defer { sizes.deallocate(); buffer.deallocate() }
        let v4 = NSNumber(value: AF_INET)
        let v6 = NSNumber(value: AF_INET6)
        while isForwarding {
            let count = Int(H2TReadPackets(buffer, Int32(capacity), sizes, Int32(slots)))
            guard (1...slots).contains(count), isForwarding else { return }
            // This loop can live for days. Drain Objective-C temporaries here,
            // not when the dispatch work item eventually exits.
            autoreleasepool {
                var packets = [Data]()
                var families = [NSNumber]()
                packets.reserveCapacity(count)
                families.reserveCapacity(count)
                var bytes: Int64 = 0
                for index in 0..<count {
                    let length = Int(sizes[index])
                    guard (20...mtu).contains(length) else { continue }
                    let src = buffer.advanced(by: index * mtu)
                    let version = src.load(as: UInt8.self) >> 4
                    guard version == 4 || (version == 6 && length >= 40) else { continue }
                    // NE may retain a packet after writePackets returns.
                    let data = Data(bytes: src, count: length)
                    if localJIT != nil, H2TLocalJIT.isLocalPeer(data, at: 12) { continue }
                    packets.append(data)
                    families.append(version == 4 ? v4 : v6)
                    bytes += Int64(length)
                }
                guard !packets.isEmpty, isForwarding else { return }
                if flow.writePackets(packets, withProtocols: families) {
                    recordTraffic(received: bytes)
                } else {
                    recordDrop(packets.count)
                }
            }
        }
    }
}
