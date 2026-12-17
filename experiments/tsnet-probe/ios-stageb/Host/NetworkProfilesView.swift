import SwiftUI

#if os(iOS)
// Public routes are separate from physical LAN sharing and the two exit roles.
// Only explicit addresses or exact names may be advertised. DNS resolution and
// the final decision about reachable prefixes belong to the tunnel.
struct H2TSelectedRoutes: Equatable {
    let scope: String?
    let ownerID: String
    var legacyAll: Bool
    var acceptLAN: Bool
    var acceptXKeen: Bool
    var services: Int
    var sourceID: String
    var sharePublic: Bool
    var publicRoutes: String

    init(_ values: [String: Any]? = nil, scope: String? = nil, ownerID: String = "") {
        self.scope = scope
        self.ownerID = ownerID
        let policy = H2TVPNPreferences.WiFiGateway(values ?? [:]).receivePolicy(scope: scope)
        legacyAll = policy.legacyAll
        acceptLAN = policy.lan || policy.legacyAll
        acceptXKeen = policy.usesXKeen && ownerID == policy.ownerID
        services = acceptXKeen ? policy.services : 0
        sourceID = acceptXKeen ? policy.sourceID : ""
        sharePublic = values?["sharePublic"] as? Bool ?? false
        publicRoutes = values?["publicRoutes"] as? String ?? ""
    }

    var receives: Bool { legacyAll || acceptLAN || acceptXKeen }
    var summary: String {
        switch (receives, sharePublic) {
        case (true, true): return "Приём и раздача"
        case (true, false): return "Приём"
        case (false, true): return "Раздача"
        case (false, false): return "Выкл."
        }
    }

    private static func prefix(_ value: String) -> String? {
        // The shared parser also excludes loopback, link-local, tailnet and
        // multicast addresses. Require the exact base to avoid broadening a host.
        let cidr = value.contains("/") ? value : value + "/32"
        return H2TWiFiRoutes.isPublicSite(cidr) ? cidr : nil
    }

    private static func domain(_ value: String) -> String? {
        guard value.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let name = (value.hasSuffix(".") ? String(value.dropLast()) : value).lowercased()
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard name.count <= 253, labels.count > 1, let last = labels.last,
              last.contains(where: { $0.isLetter }),
              name != "ts.net", !name.hasSuffix(".ts.net"),
              !["local", "localhost", "lan", "home", "internal", "invalid", "arpa", "onion", "ts", "test", "example"].contains(String(last)),
              labels.allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }) else { return nil }
        return name
    }

    func checked() throws -> Self {
        if !legacyAll && acceptXKeen {
            guard scope != nil, !ownerID.isEmpty, !sourceID.isEmpty, sourceID != ownerID else {
                throw H2TProfileUIError("Подключитесь к VPN и выберите источник маршрутов XKeen.")
            }
        }
        guard publicRoutes.utf8.count <= 8192 else { throw H2TProfileUIError("Список слишком длинный.") }
        let entries = publicRoutes.split { $0.isNewline || $0 == "," }
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !sharePublic || !entries.isEmpty else { throw H2TProfileUIError("Добавьте хотя бы один адрес для раздачи.") }
        guard entries.count <= 32 else { throw H2TProfileUIError("Допустимо не более 32 записей.") }
        var result = [String]()
        var prefixes = [String]()
        for (index, entry) in entries.enumerated() {
            if let cidr = Self.prefix(entry) {
                guard !prefixes.contains(where: { H2TWiFiRoutes.overlaps(cidr, $0) }) else {
                    throw H2TProfileUIError("Запись \(index + 1) пересекается с другим адресом в списке.")
                }
                prefixes.append(cidr)
                result.append(cidr)
            } else if let name = Self.domain(entry) {
                guard !result.contains(name) else { throw H2TProfileUIError("Запись \(index + 1) повторяет домен.") }
                result.append(name)
            } else {
                throw H2TProfileUIError("Проверьте запись \(index + 1). Укажите точный домен, публичный IPv4 или адрес начала подсети с маской от /24 до /32.")
            }
        }
        var copy = self
        copy.publicRoutes = result.joined(separator: ",")
        return copy
    }
}

@MainActor
struct H2TSelectedRoutesView: View {
    @ObservedObject var vpn: H2TVPNController
    let server: String?
    @State private var saved = H2TSelectedRoutes()
    @State private var draft = H2TSelectedRoutes()
    @State private var loaded = false
    @State private var confirmation = false
    @State private var formError = ""
    @FocusState private var typing: Bool

    private var locked: Bool {
        vpn.busy || vpn.savingAutoConnect || vpn.retryingConnection ||
        (vpn.active && !vpn.running) || (vpn.running && (vpn.providerUnavailable || vpn.gatewayPhase == .applying))
    }

    private var list: Binding<String> {
        Binding(get: { draft.publicRoutes.replacingOccurrences(of: ",", with: "\n") },
                set: { draft.publicRoutes = $0.replacingOccurrences(of: "\n", with: ",") })
    }

    var body: some View {
        Form {
            if let server, server == vpn.routeSettingsServer, loaded {
                if vpn.providerUnavailable || vpn.retryingConnection {
                    ZProviderNotice(vpn: vpn)
                } else {
                    receive
                    share
                    if saved != draft { changes }
                }
                Section {
                    LabeledContent("Сервер", value: H2TServerAddress.displayName(server))
                    LabeledContent("Сохранено", value: saved.summary)
                    if saved.acceptXKeen && saved.services != 0 {
                        LabeledContent("Выбрано", value: H2TReceivePolicy.serviceNames(saved.services))
                    }
                    if !vpn.profileError.isEmpty {
                        Text(vpn.profileError).foregroundStyle(.orange)
                    } else if vpn.running && !vpn.providerUnavailable && !vpn.wifiGatewayStatus.isEmpty {
                        Text(vpn.wifiGatewayStatus).foregroundStyle(.secondary)
                    } else if !vpn.running {
                        Text("Настройки применятся при подключении VPN.").foregroundStyle(.secondary)
                    }
                } header: { Text("Состояние") }
            } else {
                Text("Сначала подключитесь к серверу Headscale и откройте маршруты заново.")
            }
        }
        .navigationTitle("Маршруты")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            guard !loaded, let server, server == vpn.routeSettingsServer else { return }
            saved = vpn.selectedRoutes
            draft = saved
            loaded = true
        }
        .onChange(of: vpn.selectedRoutes) { _, value in
            guard loaded, server == vpn.routeSettingsServer, value != saved else { return }
            confirmation = false
            let edited = draft != saved
            saved = value
            draft = value
            if edited { formError = "Профиль изменился. Открыты его текущие настройки." }
        }
        .onChange(of: draft) { _, _ in formError = "" }
        .confirmationDialog("Применить изменения маршрутов?", isPresented: $confirmation, titleVisibility: .visible) {
            Button("Применить") { apply() }.disabled(locked)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(receiveSummary + " " +
                 (draft.sharePublic ? "Другие устройства смогут обращаться к указанным адресам через это устройство. Доступ зависит от правил сервера." :
                    "Раздача публичных адресов выключена.") + " Настройки локальных сетей и Exit Node сохранятся.")
        }
    }

    private var sources: [H2TDevice] {
        vpn.devices.filter { !$0.selfDevice && !$0.id.isEmpty && $0.id != draft.ownerID }
    }

    private var selectedSource: H2TDevice? { sources.first { $0.id == draft.sourceID } }

    private var receiveSummary: String {
        if draft.legacyAll { return "Сохраняется приём всех маршрутов по прежним правилам." }
        let lan = draft.acceptLAN ? "Приём LAN включён." : "Приём LAN выключен."
        guard draft.acceptXKeen else { return lan + " Приём XKeen выключен." }
        if draft.services != 0 {
            let router = selectedSource?.title ?? draft.sourceID
            let names = H2TReceivePolicy.serviceNames(draft.services)
            return lan + " Через \(router) пойдут только выбранные сервисы (\(names)). Прежний список публичных IP не используется. Остальные сайты открываются напрямую."
        }
        return lan + " В профиле «\(vpn.appliedProfile)» все подходящие публичные IPv4 будут идти через \(selectedSource?.title ?? draft.sourceID)."
    }

    private var receive: some View {
        Section {
            if saved.legacyAll {
                Toggle("Все маршруты (0.16.0)", isOn: $draft.legacyAll)
            }
            if !draft.legacyAll {
                Toggle("Принимать локальные сети (LAN)", isOn: $draft.acceptLAN)
                Toggle("Принимать маршруты XKeen", isOn: $draft.acceptXKeen)
                    .disabled(draft.scope == nil || draft.ownerID.isEmpty)
                if draft.acceptXKeen {
                    sourcePicker
                    Toggle("Только выбранные сервисы", isOn: Binding(
                        get: { draft.services != 0 }, set: { draft.services = $0 ? 7 : 0 }))
                    if draft.services != 0 {
                        serviceToggle("YouTube", bit: 1)
                        serviceToggle("Instagram", bit: 2)
                        serviceToggle("ChatGPT", bit: 4)
                    }
                }
            }
        } header: {
            Text("Через другие устройства")
        } footer: {
            if draft.legacyAll {
                Text("Сохранён прежний приём локальных и публичных сетей от всех устройств. Выключите его, чтобы выбрать источник XKeen. После применения прежний режим исчезнет.")
            } else {
                Text("LAN открывает доступ к частным подсетям других устройств. Для приёма только XKeen оставьте LAN выключенным.")
                if draft.scope == nil || draft.ownerID.isEmpty {
                    Text("Чтобы выбрать источник XKeen, подключитесь к VPN и дождитесь загрузки устройств.")
                } else if draft.acceptXKeen && draft.services != 0 {
                    Text("На роутере разрешите доступ этому устройству. Через XKeen пойдут выбранные домены и их поддомены. Остальные сайты открываются напрямую. Если роутер недоступен, используется обычное подключение. Собственный DNS приложений может обойти правила. При недоступности имён узлов MagicDNS используйте IP.")
                } else if draft.acceptXKeen {
                    Text("Для профиля «\(vpn.appliedProfile)» принимаются все разрешённые сервером публичные IPv4 от /24 до /32 выбранного узла, включая адреса других сайтов на том же IP. Конфигурация XKeen не копируется.")
                    Text("Устройство можно выбрать до публикации маршрутов. Если источник отключится, после проверки эти адреса снова будут открываться обычным способом.")
                    if !vpn.exitNodeID.isEmpty { Text("Приём возобновится после отключения Exit Node.") }
                }
            }
        }
    }

    @ViewBuilder private func serviceToggle(_ label: String, bit: Int) -> some View {
        Toggle(label, isOn: Binding(get: { draft.services & bit != 0 }, set: { enabled in
            if enabled { draft.services |= bit } else if draft.services != bit { draft.services &= ~bit }
        })).disabled(draft.services == bit)
    }

    @ViewBuilder private var sourcePicker: some View {
        Picker("Источник", selection: $draft.sourceID) {
            Text("Выберите устройство").tag("")
            if !draft.sourceID.isEmpty, selectedSource == nil {
                Text("Устройство недоступно").tag(draft.sourceID)
            }
            ForEach(sources) { device in
                Text("\(device.title) · \(device.address)\(device.online ? "" : " · не в сети")").tag(device.id)
            }
        }
        .pickerStyle(.navigationLink)
        if sources.isEmpty {
            Button("Обновить список устройств") { vpn.refreshDevices() }
        } else if !draft.sourceID.isEmpty && selectedSource?.online != true {
            Text("Источник недоступен. Другой узел автоматически выбран не будет.").foregroundStyle(.secondary)
        }
    }

    private var share: some View {
        Section {
            Toggle("Раздавать маршруты", isOn: $draft.sharePublic)
            if draft.sharePublic || !draft.publicRoutes.isEmpty {
                TextField("Домен, IPv4 или подсеть", text: list, axis: .vertical)
                    .lineLimit(3...10)
                    .font(.body.monospaced())
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .accessibilityLabel("Публичные адреса для раздачи")
                if !draft.publicRoutes.isEmpty {
                    Button("Очистить список", role: .destructive) {
                        draft.publicRoutes = ""
                        draft.sharePublic = false
                    }
                }
            }
        } header: { Text("Через это устройство") } footer: {
            Text("До 32 записей через запятую или по одной в строке. Укажите точный домен без маски, публичный IPv4 или подсеть от /24 до /32. Для локальных адресов откройте «Локальные сети».")
            if draft.sharePublic {
                Text("Для домена объявляются найденные IPv4-адреса. Поддомены добавляйте отдельно. Сайты с общим IP тоже могут сменить маршрут. В Headscale может потребоваться одобрение.")
                Text("Если системный DNS указывает на сам телефон или Tailscale, для доменов используется резервный DNS Cloudflare.")
            }
        }
    }

    private var changes: some View {
        Section {
            if !formError.isEmpty { Text(formError).foregroundStyle(.red) }
            Button("Проверить и применить") {
                typing = false
                do {
                    _ = try draft.checked()
                    confirmation = true
                } catch { formError = error.localizedDescription }
            }.disabled(locked)
            Button("Отменить изменения") { draft = saved }
        }
    }

    private func apply() {
        guard !locked, let server, server == vpn.routeSettingsServer else { return }
        formError = vpn.saveSelectedRoutes(draft, replacing: saved, server: server)
        if formError.isEmpty {
            saved = vpn.selectedRoutes
            draft = saved
        }
    }
}

@MainActor
struct H2TWiFiGatewayView: View {
    @ObservedObject var vpn: H2TVPNController
    private struct Address: Identifiable {
        let id = UUID()
        var text = ""
    }

    @State private var saved: H2TVPNPreferences.WiFiGateway?
    @State private var loaded = false
    @State private var selection: String?
    @State private var manual = false
    @State private var addresses = [Address()]
    @State private var formError = ""
    @State private var confirmingTemporary = false

    private var enabled: Bool { saved?.enabled == true }
    private var networks: [H2TLocalNetwork] {
        vpn.running && !vpn.providerUnavailable ? vpn.localNetworks : []
    }
    private func overlaps(_ network: H2TLocalNetwork) -> Bool {
        networks.contains {
            $0.interface != network.interface && H2TWiFiRoutes.overlaps($0.subnet, network.subnet)
        }
    }
    private var selected: H2TLocalNetwork? {
        networks.first { $0.id == selection && $0.canShare && !overlaps($0) }
    }
    private func matchesSaved(_ network: H2TLocalNetwork) -> Bool {
        guard let saved, (saved.kind ?? "wifi") == network.kind,
              saved.interface == nil || saved.interface == network.interface,
              saved.localSubnet == nil || saved.localSubnet == network.subnet else { return false }
        if network.kind == "ethernet" || network.temporaryWiFi {
            return !network.binding.isEmpty && saved.binding == network.binding
        }
        return !network.ssid.isEmpty && saved.ssid == network.ssid
    }

    private var input: String { addresses.map(\.text).joined(separator: ",") }
    private var hasBlankAddress: Bool {
        addresses.contains { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var normalized: String? {
        guard let selected, !manual || !hasBlankAddress,
              let routes = H2TWiFiRoutes.advertised(manual ? input : "", on: selected.subnet),
              !routes.isEmpty else { return nil }
        return manual ? routes : ""
    }
    private var changed: Bool {
        guard enabled, let selected, matchesSaved(selected) else { return true }
        return saved?.subnet != normalized
    }
    private var pending: Bool {
        vpn.busy || vpn.retryingConnection || (vpn.active && !vpn.running) ||
            (vpn.running && (vpn.providerUnavailable || vpn.gatewayPhase == .applying))
    }

    var body: some View {
        Form {
            if vpn.providerUnavailable || vpn.retryingConnection {
                ZProviderNotice(vpn: vpn)
            } else {
                networkSection
                if selected != nil {
                    addressSection
                    if changed {
                        Section {
                            Button(enabled ? "Сохранить изменения" : "Открыть доступ") {
                                if selected?.temporaryWiFi == true { confirmingTemporary = true }
                                else { apply() }
                            }
                                .disabled(pending || normalized == nil)
                        } footer: {
                            Text("Маршруты могут потребовать одобрения в Headscale.")
                        }
                    }
                }
                if enabled { savedSection }
                if !formError.isEmpty {
                    Text(formError).foregroundStyle(.red)
                }
            }
        }
        .confirmationDialog("Открыть доступ через Wi-Fi без имени?", isPresented: $confirmingTemporary,
                            titleVisibility: .visible) {
            Button("Открыть для этого подключения") { apply() }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Проверьте адреса. Будут объявлены " + (normalized.flatMap { $0.isEmpty ? selected?.subnet : $0 } ?? "только выбранные адреса") + ". После смены сети, пробуждения или перезапуска VPN понадобится новое подтверждение.")
        }
        .navigationTitle("Локальные сети")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            loadSettings()
            vpn.refreshExtensionStatus()
        }
        .refreshable {
            if vpn.providerUnavailable { vpn.retryConnection() }
            else { vpn.refreshExtensionStatus() }
        }
        .onChange(of: networks) { selectInitialNetwork() }
        .onChange(of: vpn.profileError) { _, error in
            if !vpn.providerUnavailable { formError = error }
        }
    }

    private var networkSection: some View {
        Section {
            if !vpn.running {
                Text("Подключитесь к Headscale, чтобы выбрать сеть.")
            } else if networks.isEmpty {
                Text("Подключитесь к Wi-Fi или Ethernet с IPv4 и обновите список.")
                Button("Обновить список") { vpn.refreshExtensionStatus() }
            } else {
                ForEach(networks) { network in
                    Button { select(network) } label: {
                        HStack(spacing: 12) {
                            ZTile(network.kind == "ethernet" ? "cable.connector" : "wifi",
                                  color: network.kind == "ethernet" ? H2TStyle.indigo : H2TStyle.accent)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(network.title).font(.headline)
                                Text(network.subnet).font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if overlaps(network) {
                                    Text("Подсети пересекаются. Отключите один из адаптеров.")
                                        .font(.footnote).foregroundStyle(.secondary)
                                } else if !network.canShare {
                                    Text(network.kind == "wifi" && network.ssid.isEmpty
                                         ? "Не удалось узнать имя Wi-Fi."
                                         : "Нет подходящей подсети IPv4.")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if selected?.id == network.id {
                                Image(systemName: "checkmark").foregroundStyle(H2TStyle.accent)
                                    .accessibilityLabel("Выбрано")
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(.primary)
                    .disabled(!network.canShare || overlaps(network) || pending)
                }
            }
        } header: {
            Text("Wi-Fi и Ethernet")
        } footer: {
            if selected?.temporaryWiFi == true {
                Text("iOS скрыла имя Wi-Fi. Сверьте подсеть перед подтверждением. Доступ действует до смены подключения, пробуждения или перезапуска VPN.")
            } else if networks.contains(where: { $0.ssid.isEmpty && $0.kind == "wifi" && !$0.temporaryWiFi }) {
                Text("Проверяю подключение Wi-Fi. Для определения имени сети требуется право Access Wi-Fi Information при подписи.")
            } else if let selected, enabled && !matchesSaved(selected) {
                Text("После сохранения доступ к предыдущей сети выключится.")
            } else if let selected, selected.kind == "ethernet" {
                Text("При перезапуске VPN или переподключении адаптера подтвердите сеть заново.")
            } else if networks.count > 1 {
                Text("Выберите одну подключённую сеть. Доступ к её устройствам зависит от правил Headscale.")
            } else if selected != nil {
                Text("Доступ действует только в этой сети Wi-Fi и зависит от правил Headscale.")
            }
        }
    }

    private var savedSection: some View {
        Section {
            if let saved {
                let name = saved.kind == "ethernet" ? "Ethernet" : (saved.ssid.isEmpty ? "Wi-Fi · " + (saved.localSubnet ?? "") : saved.ssid)
                LabeledContent("Сеть", value: name)
                if !vpn.running {
                    Text("Доступ приостановлен до подключения VPN.").foregroundStyle(.secondary)
                } else if !vpn.advertisedSubnet.isEmpty {
                    Text(vpn.advertisedSubnet.replacingOccurrences(of: ",", with: ", "))
                        .font(.subheadline.monospacedDigit()).textSelection(.enabled)
                } else if !vpn.wifiGatewayStatus.isEmpty {
                    Text(vpn.wifiGatewayStatus).foregroundStyle(.secondary)
                }
            }
            Button("Закрыть доступ к сети", role: .destructive) { turnOff() }
                .disabled(pending)
        } header: {
            Text("Сохранённый доступ")
        } footer: {
            if saved?.exit == true && saved?.independentExit != true {
                Text("К этой сети привязан Exit Node. При смене сети или отключении доступа он тоже выключится.")
            }
        }
    }

    private var addressSection: some View {
        Section {
            Picker("Что открыть", selection: $manual) {
                Text("Вся сеть").tag(false)
                Text("IP и подсети").tag(true)
            }
            .pickerStyle(.segmented)
            if manual {
                ForEach($addresses) { $entry in
                    HStack(spacing: 8) {
                        TextField("IP или подсеть", text: $entry.text)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if addresses.count > 1 {
                            Button(role: .destructive) {
                                let id = entry.id
                                addresses.removeAll { $0.id == id }
                            } label: {
                                Image(systemName: "minus.circle").frame(width: 44, height: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Удалить адрес \(entry.text)")
                        }
                    }
                }
                if addresses.count < H2TWiFiRoutes.maximumCount {
                    Button { addresses.append(Address()) } label: {
                        Label("Добавить адрес", systemImage: "plus")
                    }
                }
            }
        } header: {
            Text("Какие адреса открыть")
        } footer: {
            if manual {
                if let normalized {
                    if changed { Text("Маршруты для Headscale — " + normalized.replacingOccurrences(of: ",", with: ", ")) }
                } else if hasBlankAddress {
                    Text("Укажите IP устройства или подсеть, например 192.168.1.20 или 192.168.1.0/28.")
                } else {
                    Text("Укажите до \(H2TWiFiRoutes.maximumCount) адресов или подсетей внутри выбранной сети. Подсети не должны пересекаться.")
                        .foregroundStyle(.red)
                }
            } else if normalized == nil {
                Text("Эту подсеть нельзя открыть целиком. Выберите отдельные адреса.").foregroundStyle(.red)
            } else {
                Text("Доступ откроется ко всем устройствам выбранной подсети.")
            }
        }
    }

    private func loadSettings() {
        saved = vpn.wifiGatewaySettings.map(H2TVPNPreferences.WiFiGateway.init)
        selection = nil
        selectInitialNetwork()
    }

    private func selectInitialNetwork() {
        // Never move a saved rule or an unsaved draft to a different interface.
        guard selection == nil else { return }
        let choices = networks.filter { $0.canShare && !overlaps($0) }
        if let current = choices.first(where: matchesSaved) {
            select(current)
        } else if !enabled && choices.count == 1, let only = choices.first, !only.temporaryWiFi {
            select(only)
        }
    }

    private func select(_ network: H2TLocalNetwork) {
        guard network.canShare, !overlaps(network), selection != network.id else { return }
        selection = network.id
        let match = matchesSaved(network)
        let input = match ? (saved?.subnet ?? "") : ""
        // Switching adapters must not broaden a restricted draft to the entire network.
        manual = match ? !input.isEmpty : (manual || saved?.subnet.isEmpty == false)
        addresses = input.components(separatedBy: ",").map {
            Address(text: $0.hasSuffix("/32") ? String($0.dropLast(3)) : $0)
        }
        formError = ""
    }

    private func apply() {
        guard !pending, let selected, let normalized else { return }
        formError = vpn.saveLocalSharing(enabled: true, network: selected, subnet: normalized)
        if formError.isEmpty { loadSettings() }
    }

    private func turnOff() {
        guard !pending, let saved else { return }
        formError = vpn.saveLocalSharing(enabled: false, network: nil, subnet: saved.subnet)
        if formError.isEmpty { loadSettings() }
    }
}
#endif

struct H2TProfileUIError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private extension H2TNetworkProfile {
    var matchDescription: String {
        switch match {
        case .wifi: return ssids.joined(separator: ", ")
        case .otherWiFi: return "Другие сети Wi-Fi"
        case .cellular: return "Мобильная сеть"
        case .fallback: return "Остальные сети"
        }
    }
}

@MainActor private func routeTitle(_ id: String?, vpn: H2TVPNController, admin: H2TAdminStore) -> String {
    guard let id else { return "Прямой интернет" }
    guard !id.isEmpty else { return "Первый доступный узел выхода" }
    guard let peer = vpn.devices.first(where: { $0.id == id }) else { return "Узел выхода \(id)" }
    return "Через " + (admin.node(for: peer.ips)?.title ?? peer.title)
}

@MainActor private func statusTitle(_ vpn: H2TVPNController) -> String {
    if vpn.connectionPaused { return "Подключение приостановлено" }
    if !vpn.running { return "VPN отключён" }
    return vpn.appliedProfile.isEmpty ? "Определяю профиль сети" : vpn.appliedProfile
}

@MainActor
struct H2TProfileSummary: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var confirmSplit = false
    @State private var temporarySplit = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink {
                H2TNetworkProfilesView(vpn: vpn)
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "list.bullet.rectangle").foregroundStyle(H2TStyle.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(statusTitle(vpn)).font(.headline)
                        if vpn.running && !vpn.appliedProfileRevision.isEmpty {
                            Text([vpn.profileReason, routeTitle(vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID,
                                 vpn: vpn, admin: admin)].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !vpn.profileStatus.isEmpty { Text(vpn.profileStatus).font(.footnote).foregroundStyle(.orange) }
            if !vpn.connectionPaused && (vpn.recoveryExitUnavailable || vpn.profileExitUnavailable) {
                if vpn.running && !vpn.profileNetwork.isEmpty {
                    Button("Использовать прямой интернет до смены сети") { temporarySplit = true; confirmSplit = true }
                        .font(.footnote)
                } else if !vpn.running {
                    Button("Использовать прямой интернет при следующем подключении") { temporarySplit = false; confirmSplit = true }
                        .font(.footnote)
                }
            }
            if vpn.profileDocument?.override != nil {
                Button("Включить профили по сети") { vpn.resumeNetworkProfiles() }
                    .font(.footnote)
            }
            if !vpn.profileError.isEmpty { Text(vpn.profileError).font(.footnote).foregroundStyle(.orange) }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        .confirmationDialog(temporarySplit ? "Пускать интернет напрямую в этой сети?" : "Пускать интернет напрямую до включения профилей по сети?", isPresented: $confirmSplit, titleVisibility: .visible) {
            Button(temporarySplit ? "До смены сети" : "Включить прямой интернет вручную") {
                vpn.overrideRoute(.init(), temporarily: temporarySplit)
            }
            Button("Отмена", role: .cancel) {}
        }
    }
}

private enum H2TProfileSheet: Identifiable {
    case add, override
    var id: String { switch self { case .add: return "add"; case .override: return "override" } }
}

@MainActor
struct H2TNetworkProfilesView: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var sheet: H2TProfileSheet?

    var body: some View {
        List {
            Section("Текущий маршрут") {
                H2TLabelRow("Профиль", value: statusTitle(vpn))
                if vpn.running && !vpn.appliedProfileRevision.isEmpty {
                    H2TLabelRow("Маршрут", value: routeTitle(vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID, vpn: vpn, admin: admin))
                    if !vpn.profileReason.isEmpty { Text(vpn.profileReason).font(.footnote).foregroundStyle(.secondary) }
                }
                if let override = vpn.profileDocument?.override {
                    H2TLabelRow("Ручной выбор", value: routeTitle(override.route.exitID, vpn: vpn, admin: admin))
                    Text(override.networkKey == nil ? "До включения профилей по сети." : "До смены текущей сети.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Включить профили по сети") { vpn.resumeNetworkProfiles() }
                }
                Button("Выбрать маршрут вручную") { sheet = .override }
                    .disabled(vpn.profileDocument == nil)
                #if os(macOS)
                Button("Разрешить доступ к имени Wi-Fi") { vpn.requestWiFiAccess() }
                #endif
                if !vpn.profileStatus.isEmpty {
                    Text(vpn.profileStatus).foregroundStyle(.orange)
                    if !vpn.running {
                        Text("Выберите маршрут или настройте профиль и подключитесь с главного экрана.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let document = vpn.profileDocument, vpn.running,
                   document.revision.uuidString != vpn.appliedProfileRevision && vpn.profileStatus.isEmpty {
                    Text(vpn.appliedProfileRevision.isEmpty
                         ? "Ожидаю профиль. Если приложение недавно обновилось, переподключите VPN."
                         : "Ожидаю применения настроек.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section("Профили сети") {
                ForEach(vpn.profileDocument?.profiles ?? [], id: \.id) { profile in
                    NavigationLink {
                        H2TProfileEditor(vpn: vpn, original: profile)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).font(.headline)
                            Text(profile.matchDescription).font(.subheadline).foregroundStyle(.secondary)
                            Text(routeTitle(profile.route.exitID, vpn: vpn, admin: admin)).font(.footnote)
                        }
                    }
                }
                Button { sheet = .add } label: { Label("Добавить профиль", systemImage: "plus") }
                    .disabled(vpn.profileDocument == nil)
            }
            if !vpn.profileError.isEmpty {
                Section { Text(vpn.profileError).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Профили")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $sheet) { mode in
            H2TNavigation {
                switch mode {
                case .add: H2TProfileEditor(vpn: vpn, original: nil)
                case .override: H2TOverrideEditor(vpn: vpn)
                }
            }
            #if os(macOS)
            .frame(minWidth: 440, minHeight: 420)
            #endif
            .environmentObject(admin)
        }
    }
}

private enum H2TRouteChoice: String { case split, automatic, pinned }

@MainActor
private struct H2TRouteEditor: View {
    @Binding var route: H2TProfileRoute
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject var admin: H2TAdminStore
    @State private var lastPinned = ""
    private var exits: [H2TDevice] { vpn.devices.filter { $0.exitNodeOption && !$0.selfDevice } }
    private var knownExitID: String? {
        if !lastPinned.isEmpty { return lastPinned }
        return exits.first?.id
    }

    var body: some View {
        Section("Маршрут") {
            Picker("Маршрут интернета", selection: Binding(
                get: { route.exitID == nil ? H2TRouteChoice.split : (route.exitID == "" ? .automatic : .pinned) },
                set: { choice in
                    if let id = route.exitID, !id.isEmpty { lastPinned = id }
                    route.legacyFallback = false
                    switch choice {
                    case .split: route.exitID = nil
                    case .automatic: route.exitID = ""
                    case .pinned: route.exitID = knownExitID ?? ""
                    }
                })) {
                Text("Прямой интернет").tag(H2TRouteChoice.split)
                Text("Первый доступный узел выхода").tag(H2TRouteChoice.automatic)
                if knownExitID != nil || route.exitID?.isEmpty == false {
                    Text("Выбрать узел выхода").tag(H2TRouteChoice.pinned)
                }
            }
            if let selected = route.exitID, !selected.isEmpty {
                Picker("Узел выхода", selection: Binding(
                    get: { selected }, set: { route.exitID = $0; route.legacyFallback = false; lastPinned = $0 })) {
                    if !exits.contains(where: { $0.id == selected }) { Text("Сохранённый узел выхода · \(selected)").tag(selected) }
                    ForEach(exits) { device in Text(admin.node(for: device.ips)?.title ?? device.title).tag(device.id) }
                }
                if route.legacyFallback {
                    Text("Сохранённые настройки разрешают выбрать другой узел выхода, если этот недоступен.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Использовать только этот узел выхода") { route.legacyFallback = false }
                }
            }
            if route.exitID == nil {
                Toggle("Использовать DNS текущей сети", isOn: $route.networkDNS)
                Text(route.networkDNS ? "При использовании DNS текущей сети обращайтесь к устройствам Headscale по IP." : "DNS Headscale разрешает приватные имена. Остальные запросы обслуживает DNS текущей сети.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                #if os(macOS)
                Toggle("Доступ к локальной сети", isOn: $route.allowLAN)
                #else
                if #available(iOS 27, *) {
                    Toggle("Доступ к локальной сети", isOn: $route.allowLAN)
                }
                Text("Через узел выхода идёт IPv4-трафик. IPv6 использует обычное подключение.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            }
        }
        .pickerStyle(.menu)
    }
}

@MainActor
private struct H2TOverrideEditor: View {
    @ObservedObject var vpn: H2TVPNController
    @Environment(\.dismiss) private var dismiss
    @State private var route: H2TProfileRoute
    @State private var temporary: Bool
    @State private var confirm = false

    init(vpn: H2TVPNController) {
        self.vpn = vpn
        _temporary = State(initialValue: vpn.running && !vpn.profileNetwork.isEmpty)
        let matched = vpn.profileDocument?.profiles.first(where: { $0.name == vpn.appliedProfile })
        let saved = vpn.profileDocument?.override?.route ?? matched?.route ?? .init(exitID: vpn.exitNodeID.isEmpty ? nil : vpn.exitNodeID)
        _route = State(initialValue: saved)
    }

    var body: some View {
        Form {
            H2TRouteEditor(route: $route, vpn: vpn)
            Section("Использовать этот маршрут") {
                Picker("Длительность", selection: $temporary) {
                    Text("До смены сети").tag(true).disabled(!vpn.running || vpn.profileNetwork.isEmpty)
                    Text("До ручного переключения").tag(false)
                }
            }
            Button("Применить маршрут") { confirm = true }
                .disabled(temporary && (!vpn.running || vpn.profileNetwork.isEmpty))
            if !vpn.profileError.isEmpty { Text(vpn.profileError).foregroundStyle(.orange) }
        }
        .navigationTitle("Ручной выбор маршрута")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        .confirmationDialog("Применить этот маршрут?", isPresented: $confirm, titleVisibility: .visible) {
            Button(temporary ? "Применить до смены сети" : "Применить до ручного переключения") {
                if vpn.overrideRoute(route, temporarily: temporary) { dismiss() }
            }
            Button("Отмена", role: .cancel) {}
        }
    }
}

@MainActor
private struct H2TProfileEditor: View {
    @ObservedObject var vpn: H2TVPNController
    let original: H2TNetworkProfile?
    @Environment(\.dismiss) private var dismiss
    @State private var draft: H2TNetworkProfile
    @State private var ssid = ""
    @State private var confirmDelete = false
    @State private var confirmApply = false
    @State private var inputError = ""

    init(vpn: H2TVPNController, original: H2TNetworkProfile?) {
        self.vpn = vpn
        self.original = original
        _draft = State(initialValue: original ?? H2TNetworkProfile(name: "", match: .wifi))
    }

    private func addSSID() {
        guard !ssid.isEmpty else { return }
        guard ssid.utf8.count <= 32 else { inputError = "Имя Wi-Fi должно занимать до 32 байт."; return }
        guard !draft.ssids.contains(ssid) else { inputError = "Эта сеть Wi-Fi уже добавлена."; return }
        draft.ssids.append(ssid)
        ssid = ""
        inputError = ""
    }

    var body: some View {
        Form {
            Section("Профиль") {
                TextField("Имя", text: $draft.name)
                if original?.match == .fallback {
                    H2TLabelRow("Сеть", value: "Остальные сети")
                } else {
                    Picker("Сеть", selection: $draft.match) {
                        Text("Выбранные сети Wi-Fi").tag(H2TProfileMatch.wifi)
                        Text("Другие сети Wi-Fi").tag(H2TProfileMatch.otherWiFi)
                        #if os(iOS)
                    Text("Мобильная сеть").tag(H2TProfileMatch.cellular)
                    #endif
                    }
                }
                if draft.match == .wifi {
                    ForEach(draft.ssids, id: \.self) { network in
                        HStack {
                            Label(network, systemImage: "wifi")
                            Spacer()
                            Button(role: .destructive) { draft.ssids.removeAll { $0 == network } } label: {
                                Image(systemName: "minus.circle")
                            }.buttonStyle(.borderless).accessibilityLabel("Удалить сеть \(network)")
                        }
                    }
                    HStack {
                        TextField("Точное имя Wi-Fi", text: $ssid).h2tInput().onSubmit(addSSID)
                        Button("Добавить", action: addSSID).disabled(ssid.isEmpty)
                    }
                    if vpn.running && !vpn.observedSSID.isEmpty && !draft.ssids.contains(vpn.observedSSID) {
                        Button("Добавить текущий Wi-Fi · \(vpn.observedSSID)") { draft.ssids.append(vpn.observedSSID) }
                    }
                }
            }
            H2TRouteEditor(route: $draft.route, vpn: vpn)
            if let original {
                Section {
                    Button("Применить профиль") { confirmApply = true }
                        .disabled(draft != original || !ssid.isEmpty)
                    if original.match != .fallback {
                        Button("Удалить профиль", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            if !inputError.isEmpty || !vpn.profileError.isEmpty {
                Text(inputError.isEmpty ? vpn.profileError : inputError).foregroundStyle(.orange)
            }
        }
        .navigationTitle(original == nil ? "Добавить профиль" : "Изменить профиль")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    if draft.match == .wifi && !ssid.isEmpty { addSSID(); if !inputError.isEmpty { return } }
                    var profile = draft
                    profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    if profile.match != .wifi { profile.ssids = [] }
                    if vpn.saveNetworkProfile(profile, original: original) { dismiss() }
                }
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ToolbarItem(placement: .cancellationAction) {
                if original == nil { Button("Отмена") { dismiss() } }
            }
        }
        .confirmationDialog("Удалить профиль сети?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить профиль", role: .destructive) {
                if let original, vpn.deleteNetworkProfile(original) { dismiss() }
            }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Применить маршрут этого профиля?", isPresented: $confirmApply, titleVisibility: .visible) {
            if vpn.running && !vpn.profileNetwork.isEmpty {
                Button("До смены сети") {
                    if let original, vpn.applyNetworkProfile(id: original.id, temporarily: true) { dismiss() }
                }
            }
            Button("До ручного переключения") {
                if let original, vpn.applyNetworkProfile(id: original.id) { dismiss() }
            }
            Button("Отмена", role: .cancel) {}
        }
    }
}
