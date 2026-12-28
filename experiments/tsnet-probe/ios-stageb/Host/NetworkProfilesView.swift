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
    var acceptExternal: Bool
    var externalPaused: Bool
    var listPin: H2TListPin?
    var sourceIDs: Set<String>
    var selectedLists: [String: [String]]
    var standby: [String: String]
    var readers: Set<String>
    var sharePublic: Bool
    var lists: [H2TSiteList]
    fileprivate(set) var projection = ""

    init(_ values: [String: Any]? = nil, scope: String? = nil, ownerID: String = "", catalog: [H2TSiteList]? = nil) {
        self.scope = scope
        self.ownerID = ownerID
        let gateway = H2TVPNPreferences.WiFiGateway(values ?? [:])
        let policy = gateway.receivePolicy(scope: scope, includePaused: true)
        externalPaused = ownerID == policy.ownerID && gateway.siteReception(scope: scope) == false
        legacyAll = policy.legacyAll
        acceptLAN = policy.lan || policy.legacyAll
        acceptExternal = policy.usesExternal && ownerID == policy.ownerID
        sourceIDs = acceptExternal ? Set(policy.sourceIDs) : []
        selectedLists = acceptExternal ? policy.siteKeys : [:]
        standby = acceptExternal ? policy.standby : [:]
        listPin = acceptExternal ? gateway.listPin(scope: scope) : nil
        readers = ownerID == policy.ownerID ? Set(policy.readers) : []
        sharePublic = values?["sharePublic"] as? Bool ?? false
        lists = catalog ?? H2TRouteCatalog.restore(nil, legacy: values?["publicRoutes"] as? String ?? "")
    }

    var receives: Bool { legacyAll || acceptLAN || acceptExternal }
    var summary: String {
        if acceptExternal && externalPaused { return "Внешние на паузе" }
        switch (receives, sharePublic) {
        case (true, true): return "Приём и раздача"
        case (true, false): return "Приём"
        case (false, true): return "Раздача"
        case (false, false): return "Выкл."
        }
    }

    func checked() throws -> Self {
        if !legacyAll && acceptExternal {
            guard scope != nil, !ownerID.isEmpty, !sourceIDs.isEmpty, sourceIDs.count <= 64, !sourceIDs.contains(ownerID), !sourceIDs.contains("") else {
                throw H2TProfileUIError("Подключитесь к VPN и выберите от 1 до 64 источников внешних маршрутов.")
            }
        }
        if acceptExternal {
            guard selectedLists.count + standby.count <= 8, sourceIDs.count + standby.count <= 64,
                  Set(standby.values).count == standby.count, standby.allSatisfy({ selectedLists[$0.key] != nil &&
                      !$0.value.isEmpty && !sourceIDs.contains($0.value) && $0.value != ownerID }) else {
                throw H2TCatalogError("Выберите отдельный резерв для каждого источника. Вместе с резервами можно выбрать до 8 источников списков.")
            }
            guard selectedLists.count <= 8, selectedLists.allSatisfy({ sourceIDs.contains($0.key) && !$0.value.isEmpty }) else {
                throw H2TCatalogError("Выберите списки на каждом источнике. Для выборочного приёма доступны до восьми источников.")
            }
        }
        guard readers.isEmpty || (scope != nil && !ownerID.isEmpty && !readers.contains(ownerID) && readers.count <= 64) else {
            throw H2TCatalogError("Проверьте, кому открыт доступ к спискам.")
        }
        var copy = self
        if let pin = listPin, !acceptExternal || !sourceIDs.contains(pin.source) || selectedLists[pin.source]?.contains(pin.key) != true {
            copy.listPin = nil
        }
        copy.projection = try H2TRouteCatalog.projection(lists, enabled: sharePublic)
        return copy
    }
}

// Read-only snapshot. No administrative API, cookies or changes to network preferences.
@MainActor
private struct H2TInstalledRoutesView: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var test: UUID?
    @State private var answers = [String: [String]]()
    @State private var testing = false
    @State private var search = ""
    private let hosts = ["www.youtube.com", "m.youtube.com", "youtubei.googleapis.com",
                         "i.ytimg.com", "redirector.googlevideo.com", "manifest.googlevideo.com"]

    var body: some View {
        List {
            if vpn.running && !vpn.providerUnavailable && vpn.exitNodeID.isEmpty,
               let routes = vpn.installedExternal {
                if !routes.isEmpty {
                    Section {
                        Button {
                            answers = [:]
                            testing = true
                            test = UUID()
                        } label: {
                            HStack {
                                Text(testing ? "Проверяю DNS…" : "Проверить YouTube")
                                Spacer()
                                if testing { ProgressView() }
                            }
                        }.disabled(testing)
                        ForEach(hosts, id: \.self) { host in
                            if let ips = answers[host] {
                                coverage(host, ips, routes)
                            }
                        }
                    } footer: {
                        Text("Сравниваем адреса DNS этого iPhone с установленными маршрутами. Серверы видео могут меняться. Проверка не запускает ролик. IPv6 в эти правила не входит.")
                    }
                }
                Section {
                    if routes.isEmpty {
                        Text("Пока нет внешних маршрутов. Проверьте источник и одобрение подсетей на сервере.")
                    } else {
                        ForEach(routes.filter { search.isEmpty || $0.contains(search) ||
                            H2TWiFiRoutes.matchedExternal(search, in: [$0]) != nil }, id: \.self) { route in
                            Text(route).monospacedDigit().textSelection(.enabled)
                        }
                    }
                } header: { Text("Установлено IPv4 · \(routes.count)") }
            } else {
                Text(vpn.exitNodeID.isEmpty ? "Жду подтверждения маршрутов от VPN." : "Сейчас используется Exit Node.")
            }
        }
        .navigationTitle("Внешние маршруты")
        .searchable(text: $search, prompt: "Адрес IPv4 или часть подсети")
        .toolbar {
            Button("Обновить", systemImage: "arrow.clockwise") {
                vpn.refreshExtensionStatus()
            }
        }
        .onChange(of: vpn.installedExternal) { _, _ in
            test = nil
            answers = [:]
            testing = false
        }
        .task(id: test) {
            guard let request = test else { return }
            await withTaskGroup(of: (String, [String]).self) { group in
                for host in hosts {
                    group.addTask {
                        let ips = (try? await H2TConnectivityProbe.resolve(host)) ?? []
                        return (host, ips)
                    }
                }
                for await (host, ips) in group {
                    guard !Task.isCancelled, test == request else { return }
                    answers[host] = ips
                }
            }
            if test == request && !Task.isCancelled { testing = false }
        }
    }

    private func coverage(_ name: String, _ ips: [String], _ routes: [String]) -> some View {
        let v4 = ips.filter { !$0.contains(":") }
        let count = v4.filter { H2TWiFiRoutes.matchedExternal($0, in: routes) != nil }.count
        let result = v4.isEmpty ? (ips.isEmpty ? "Нет ответа DNS" : "Только IPv6") :
            "В маршрутах \(count) из \(v4.count) IPv4"
        return DisclosureGroup {
            ForEach(ips, id: \.self) { ip in
                VStack(alignment: .leading) {
                    Text(ip).monospacedDigit().textSelection(.enabled)
                    Text(H2TWiFiRoutes.matchedExternal(ip, in: routes) ?? "Вне списка")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.subheadline)
                Text(result).font(.caption)
                    .foregroundStyle(count > 0 && count == v4.count ? Color.secondary : Color.orange)
            }
        }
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
    @State private var editing: H2TSiteList?
    @State private var removing: H2TSiteList?
    @State private var remoteLists: [String: [H2TSourceList]] = [:]
    @State private var requests: [String: UUID] = [:]
    @State private var fetchedAt: [String: Date] = [:]
    @State private var search = ""
    private func querying(_ id: String) -> Bool { requests[id] != nil }
    @State private var listErrors: [String: String] = [:]

    private var locked: Bool {
        vpn.busy || vpn.savingAutoConnect || vpn.retryingConnection ||
        (vpn.active && !vpn.running) || (vpn.running && (vpn.providerUnavailable || vpn.gatewayPhase == .applying))
    }

    var body: some View {
        Form {
            if let server, server == vpn.routeSettingsServer, loaded {
                if vpn.providerUnavailable || vpn.retryingConnection {
                    ZProviderNotice(vpn: vpn)
                } else {
                    receive
                    if (saved.legacyAll || (saved.acceptExternal && !saved.externalPaused)), vpn.running, vpn.exitNodeID.isEmpty {
                        Section {
                            NavigationLink {
                                H2TInstalledRoutesView(vpn: vpn)
                            } label: {
                                LabeledContent("Установленные IPv4", value: vpn.installedExternal.map { String($0.count) } ?? "Проверка…")
                            }
                            if saved.acceptExternal && !saved.sourceIDs.isEmpty {
                                NavigationLink("Домены источников") { sourceDomains }
                            }
                        } footer: {
                            Text("В «Установленные IPv4» можно проверить адреса YouTube. Для просмотра доменов нужен доступ к спискам на источнике.")
                        }
                    }
                    share
                    if saved != draft { changes }
                }
                Section {
                    LabeledContent("Сервер", value: H2TServerAddress.displayName(server))
                    LabeledContent("Сохранено", value: saved.summary)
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
            editing = nil
            removing = nil
            resetCatalogs()
            let edited = draft != saved
            saved = value
            draft = value
            if edited { formError = "Профиль изменился. Открыты его текущие настройки." }
        }
        .onChange(of: draft) { _, _ in formError = "" }
        .onChange(of: vpn.recoveryEpoch) { _, _ in resetCatalogs() }
        .onChange(of: vpn.connectedIP) { _, _ in resetCatalogs() }
        .onChange(of: vpn.routeSettingsServer) { _, current in
            resetCatalogs()
            if current != server { editing = nil; removing = nil; confirmation = false }
        }
        .sheet(item: $editing) { row in
            H2TRouteListEditor(list: row) { updated in
                guard loaded, server != nil, server == vpn.routeSettingsServer, vpn.selectedRoutes == saved else {
                    throw H2TCatalogError("Профиль изменился. Откройте маршруты заново.")
                }
                var rows = draft.lists
                if let index = rows.firstIndex(where: { $0.id == updated.id }) { rows[index] = updated }
                else { rows.append(updated) }
                try H2TRouteCatalog.validate(rows)
                draft.lists = rows
                if !rows.contains(where: \.selected) { draft.sharePublic = false }
            }
        }
        .confirmationDialog("Удалить список из этого профиля?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { row in
            Button("Удалить «\(row.name)»", role: .destructive) {
                draft.lists.removeAll { $0.id == row.id }
                if !draft.lists.contains(where: \.selected) { draft.sharePublic = false }
            }
            Button("Отмена", role: .cancel) {}
        }
        .confirmationDialog("Применить изменения маршрутов?", isPresented: $confirmation, titleVisibility: .visible) {
            Button("Применить") { apply() }.disabled(locked)
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(routeConfirmation)
        }
    }

    private var routeConfirmation: String {
        var publication = "Раздача публичных адресов выключена."
        if draft.sharePublic {
            let names = draft.lists.filter(\.selected).map(\.name).joined(separator: ", ")
            publication = "Через это устройство: \(names). Доступ зависит от правил сервера."
        }
        return "\(receiveSummary) \(publication) Настройки локальных сетей и Exit Node сохранятся."
    }

    private var sources: [H2TDevice] {
        vpn.devices.filter { !$0.selfDevice && !$0.id.isEmpty && $0.id != draft.ownerID }
    }

    private var sourceTitle: String {
        if draft.sourceIDs.isEmpty { return "Выбрать" }
        if draft.sourceIDs.count == 1, let id = draft.sourceIDs.first {
            return sources.first { $0.id == id }?.title ?? "Недоступен"
        }
        return "Выбрано \(draft.sourceIDs.count)"
    }

    private var receiveSummary: String {
        if draft.legacyAll { return "Сохраняется прежний приём всех маршрутов." }
        let lan = draft.acceptLAN ? "Приём LAN включён." : "Приём LAN выключен."
        guard draft.acceptExternal else { return lan + " Внешние маршруты не принимаются." }
        if draft.externalPaused { return lan + " Внешние маршруты на паузе. Выбор источников сохранится." }
        let names = sources.filter { draft.sourceIDs.contains($0.id) }.map(\.title)
        return lan + " Источники внешних маршрутов: " + names.joined(separator: ", ") + "."
    }

    private func selection(_ id: String) -> Binding<Bool> {
        Binding(get: { draft.sourceIDs.contains(id) }, set: { on in
            if on { draft.sourceIDs.insert(id) } else {
                draft.sourceIDs.remove(id)
                if draft.listPin?.source == id { draft.listPin = nil }
                draft.standby.removeValue(forKey: id)
                draft.selectedLists.removeValue(forKey: id)
                requests.removeValue(forKey: id)
                fetchedAt.removeValue(forKey: id)
                remoteLists.removeValue(forKey: id)
                listErrors.removeValue(forKey: id)
            }
        })
    }

    // Reading the catalog must not change the selection or install a route.
    @Environment(\.scenePhase) private var scene

    private var sourcesToDisplay: [String] {
        saved.sourceIDs.union(saved.standby.values).sorted()
    }

    // Only poll peers authorized for named lists. Peers used solely for
    // approved IP routes require an explicit catalog request from the user.
    private func refreshCatalogs(manual: Bool) async {
        let authorized = Set(saved.selectedLists.keys).union(saved.standby.values)
        let owner = vpn.connectedIP
        for id in sourcesToDisplay {
            guard !Task.isCancelled, scene == .active, !locked, vpn.running, vpn.exitNodeID.isEmpty,
                  vpn.routeSettingsServer == server, vpn.connectedIP == owner,
                  vpn.selectedRoutes == saved, saved.acceptExternal, !saved.externalPaused else { return }
            if !authorized.contains(id) && !(manual && (remoteLists[id] != nil || listErrors[id] != nil)) { continue }
            guard sources.contains(where: { $0.id == id && $0.online }) else {
                remoteLists.removeValue(forKey: id)
                fetchedAt.removeValue(forKey: id)
                continue
            }
            await requestLists(id)
        }
    }

    private var sourceDomains: some View {
        List {
            if vpn.running, vpn.routeSettingsServer == server, vpn.selectedRoutes == saved, !vpn.providerUnavailable {
                ForEach(sourcesToDisplay, id: \.self) { id in
                    if let device = sources.first(where: { $0.id == id }), device.online {
                        Section {
                            let rows = remoteLists[id] ?? []
                            if saved.standby.values.contains(id) {
                                Text("Резервный источник").font(.footnote).foregroundStyle(.secondary)
                            } else if saved.selectedLists[id] == nil {
                                Text("Приём по IP. Просмотр доменов не меняет настройки DNS.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            let results = rows.filter { $0.matches(search) }
                            if results.isEmpty && !rows.isEmpty {
                                Text("Совпадений нет").foregroundStyle(.secondary)
                            }
                            ForEach(results) { item in
                                DisclosureGroup {
                                    ForEach(item.domains + item.routes, id: \.self) { name in
                                        Text(name).font(.callout.monospaced()).textSelection(.enabled)
                                    }
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(item.name)
                                        let chosen = saved.selectedLists[id]?.contains(item.key) == true
                                        Text("Доменов \(item.domains.count) · IPv4 \(item.routes.count)" + (chosen ? " · Выбрано" : ""))
                                            .font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            syncInfo(id)
                            if let message = listErrors[id] {
                                Text(message).font(.footnote).foregroundStyle(.secondary)
                            }
                            Button(querying(id) ? "Загрузка…" : (rows.isEmpty ? "Получить списки" : "Обновить списки")) { fetchLists(id) }
                                .disabled(querying(id))
                        } header: { Text(device.title) }

                    } else {
                        Text("Источник не в сети").foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Откройте маршруты заново после подключения к выбранной сети.")
            }
        }
        .refreshable { await refreshCatalogs(manual: true) }
        .task(id: scene) {
            guard scene == .active else { return }
            while !Task.isCancelled {
                await refreshCatalogs(manual: false)
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            }
        }
        .searchable(text: $search, prompt: "Список, поддомен или IPv4")
        .navigationTitle("Домены источников")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func resetCatalogs() {
        requests.removeAll()
        remoteLists.removeAll()
        fetchedAt.removeAll()
        listErrors.removeAll()
    }

    @ViewBuilder private func syncInfo(_ id: String) -> some View {
        if let updated = fetchedAt[id] {
            HStack {
                Text("Списков: \(remoteLists[id]?.count ?? 0)")
                Spacer()
                Text("Получено")
                Text(updated, style: .time)
            }
            .font(.footnote).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        }
    }

    private func fetchLists(_ id: String) {
        Task { @MainActor in await requestLists(id) }
    }

    private func requestLists(_ id: String) async {
        guard !querying(id), let server, server == vpn.routeSettingsServer else { return }
        let request = UUID()
        requests[id] = request
        listErrors.removeValue(forKey: id)
        let identity = draft.ownerID
        let ip = vpn.connectedIP
        do {
            defer { if requests[id] == request { requests.removeValue(forKey: id) } }
            do {
                let found = try await vpn.fetchLists(peer: id, server: server)
                guard requests[id] == request, server == vpn.routeSettingsServer, draft.ownerID == identity,
                      vpn.running, vpn.connectedIP == ip,
                      sourcesToDisplay.contains(id) || draft.sourceIDs.contains(id) || draft.standby.values.contains(id) else { return }
                remoteLists[id] = found
                fetchedAt[id] = Date()
                if found.isEmpty { listErrors[id] = "У источника нет активных списков." }
            } catch {
                guard requests[id] == request, server == vpn.routeSettingsServer, draft.ownerID == identity else { return }
                remoteLists.removeValue(forKey: id)
                fetchedAt.removeValue(forKey: id)
                remoteLists.removeValue(forKey: id)
                listErrors[id] = error.localizedDescription + " На роутере откройте «Публикация маршрутов → Маршруты DNS → Доступ к спискам» и выберите этот iPhone или iPad."
            }
        }
    }

    private func listSwitch(_ id: String, _ key: String) -> Binding<Bool> {
        Binding(get: { draft.selectedLists[id]?.contains(key) == true }, set: { on in
            var keys = Set(draft.selectedLists[id] ?? [])
            if on { keys.insert(key) } else { keys.remove(key) }
            draft.selectedLists[id] = keys.sorted()
            if !on, draft.listPin?.source == id, draft.listPin?.key == key { draft.listPin = nil }
        })
    }

    @ViewBuilder private func standbyPicker(_ id: String) -> some View {
        let options = sources.filter { !draft.sourceIDs.contains($0.id) &&
            (!draft.standby.values.contains($0.id) || draft.standby[id] == $0.id) }
        Picker("Резервный источник", selection: Binding(get: { draft.standby[id] ?? "" }, set: { value in
            if value.isEmpty { draft.standby.removeValue(forKey: id) }
            else { draft.standby[id] = value }
        })) {
            Text("Без резерва").tag("")
            ForEach(options) { peer in Text(peer.title).tag(peer.id) }
            if let value = draft.standby[id], !options.contains(where: { $0.id == value }) {
                Text("Недоступен").tag(value)
            }
        }
        if let alternate = draft.standby[id] {
            Text("Если у основного источника нет доступного маршрута, телефон проверит одноимённый список на резервном. Содержимое может отличаться. На обоих роутерах разрешите чтение списков.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Сверить резерв") { fetchLists(alternate) }.disabled(querying(alternate))
            if let lists = remoteLists[alternate] {
                let present = Set(lists.map(\.key))
                let count = (draft.selectedLists[id] ?? []).filter { present.contains($0) }.count
                Text("Совпадений по названию: \(count) из \(draft.selectedLists[id]?.count ?? 0)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error = listErrors[alternate] { Text(error).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func remoteChoices(_ device: H2TDevice) -> some View {
        let id = device.id
        let picked = draft.selectedLists[id]
        let rows = remoteLists[id] ?? []
        DisclosureGroup {
            Toggle("Все маршруты источника", isOn: Binding(get: { draft.selectedLists[id] == nil }, set: { all in
                if all {
                    draft.selectedLists.removeValue(forKey: id)
                    if draft.listPin?.source == id { draft.listPin = nil }
                    draft.standby.removeValue(forKey: id)
                }
                else { draft.selectedLists[id] = []; fetchLists(id) }
            }))
            if picked == nil {
                Text("Принимаются маршруты по IP. Чтобы посмотреть домены без смены режима, нажмите «Обновить списки».")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(rows) { item in
                if picked != nil {
                    Toggle(isOn: listSwitch(id, item.key)) {
                        Text(item.name)
                        Text("Домены \(item.domains.count) · IPv4 \(item.routes.count)")
                    }
                }
                if picked?.contains(item.key) == true { pinControl(id, item.key, item.name) }
                DisclosureGroup("Домены и сети · " + item.name) {
                    ForEach(item.domains + item.routes, id: \.self) { text in
                        Text(text).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if picked != nil {
                standbyPicker(id)
                ForEach((picked ?? []).filter { key in !rows.contains { $0.key == key } }, id: \.self) { key in
                    Toggle("Сохранённый список · " + String(key.prefix(6)), isOn: listSwitch(id, key))
                    pinControl(id, key, "Сохранённый список")
                }
            }
            syncInfo(id)
            if let message = listErrors[id] { Text(message).font(.footnote).foregroundStyle(.secondary) }
            Button(querying(id) ? "Загрузка…" : "Обновить списки") { fetchLists(id) }
                .disabled(querying(id) || !device.online)
        } label: {
            LabeledContent("Списки и DNS", value: picked == nil ? "Все маршруты" : "Выбрано \(picked?.count ?? 0)")
        }
        .onAppear { if picked != nil && remoteLists[id] == nil && device.online { fetchLists(id) } }
    }

    @ViewBuilder private func pinControl(_ source: String, _ key: String, _ name: String) -> some View {
        let pinned = draft.listPin?.source == source && draft.listPin?.key == key
        Button {
            draft.listPin = pinned ? nil : H2TListPin(source: source, key: key)
        } label: {
            Label((pinned ? "Убрать с виджета · " : "На виджет · ") + name, systemImage: pinned ? "pin.slash" : "pin")
        }
        .disabled(draft.listPin?.paused == true)
    }

    private var receive: some View {
        Section {
            if saved.legacyAll {
                Toggle("Прежний приём всех маршрутов", isOn: $draft.legacyAll)
            }
            if !draft.legacyAll {
                Toggle("Принимать локальные сети (LAN)", isOn: $draft.acceptLAN)
                Toggle("Принимать внешние маршруты", isOn: $draft.acceptExternal)
                    .disabled(draft.scope == nil || draft.ownerID.isEmpty)
                if draft.acceptExternal {
                    Toggle("Пауза внешних маршрутов", isOn: $draft.externalPaused)
                    if let pin = draft.listPin {
                        let name = remoteLists[pin.source]?.first { $0.key == pin.key }?.name ?? String(pin.key.prefix(6))
                        Toggle("Пауза одного списка · " + name, isOn: Binding(
                            get: { draft.listPin?.paused == true }, set: { draft.listPin?.paused = $0 }
                        ))
                        Text("На среднем виджете кнопка со значком списка управляет этим списком. При паузе трафик может идти напрямую. Чтобы сменить закрепление, сначала снимите паузу списка.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if draft.externalPaused {
                        Text("Выбор источников сохранён. До возобновления запросы к этим сайтам могут идти напрямую.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    NavigationLink {
                        Form {
                            Section {
                                ForEach(sources) { device in
                                    Toggle(isOn: selection(device.id)) {
                                        Text(device.title)
                                        Text(device.address + (device.online ? "" : " · не в сети"))
                                            .foregroundStyle(.secondary)
                                    }
                                    .disabled(draft.standby.values.contains(device.id))
                                    if draft.sourceIDs.contains(device.id) { remoteChoices(device) }
                                }
                                ForEach(draft.sourceIDs.subtracting(sources.map(\.id)).sorted(), id: \.self) { id in
                                    Toggle("Недоступный узел · " + id, isOn: selection(id))
                                }
                                Button("Обновить список") { vpn.refreshDevices() }
                            } footer: {
                                Text("Для выбора по имени раскройте «Списки и DNS» и отключите «Все маршруты источника». Один из выбранных списков можно закрепить на виджете. Имена и поддомены проверяются через выбранный источник. Если он недоступен, может использоваться обычный путь.")
                            }
                        }.navigationTitle("Источники")
                    } label: {
                        LabeledContent("Источники", value: sourceTitle)
                    }
                }
            }
        } header: { Text("Приём маршрутов") } footer: {
            if draft.legacyAll {
                Text("Выключите прежний режим, чтобы отдельно выбрать LAN и внешние маршруты.")
            } else if draft.scope == nil || draft.ownerID.isEmpty {
                Text("Подключитесь к VPN, чтобы выбрать источники.")
            } else {
                Text("Приём не меняет публикацию ваших сетей. От выбранных источников принимаются одобренные IPv4 от /14 до /32. Всего до 1024 маршрутов вместе с LAN. Общие адреса могут затронуть другие сайты.")
                if !vpn.exitNodeID.isEmpty { Text("Для выборочного приёма отключите Exit Node.") }
            }
        }
    }

    private func selection(for row: H2TSiteList) -> Binding<Bool> {
        Binding(get: { draft.lists.first { $0.id == row.id }?.selected ?? false }, set: { active in
            guard let index = draft.lists.firstIndex(where: { $0.id == row.id }) else { return }
            draft.lists[index].selected = active
            if !draft.lists.contains(where: \.selected) { draft.sharePublic = false }
        })
    }

    @ViewBuilder private var share: some View {
        Section {
            ForEach(draft.lists) { row in
                HStack {
                    Button { editing = row } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.name).font(.body)
                            Text(row.summary).font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Редактировать список")
                    Toggle("Выбрать «\(row.name)»", isOn: selection(for: row))
                        .labelsHidden()
                        .disabled(!row.publishable)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Удалить", systemImage: "trash", role: .destructive) { removing = row }
                }
            }
            Button { editing = H2TSiteList() } label: { Label("Добавить список", systemImage: "plus") }
        } header: {
            Text("Списки маршрутов")
        } footer: {
            Text("Записей \(draft.lists.reduce(0) { $0 + $1.entries.count }) из 2048. Добавьте список вручную или загрузите TXT из TailscaleKeen. Отметьте нужные списки и включите публикацию ниже.")
        }

        Section {
            Toggle("Публиковать маршруты", isOn: $draft.sharePublic)
                .disabled(!draft.sharePublic && !draft.lists.contains(where: \.selected))
            if !draft.lists.isEmpty && !draft.ownerID.isEmpty {
                NavigationLink {
                    Form {
                        Section {
                            ForEach(sources) { device in
                                Toggle(device.title, isOn: Binding(get: { draft.readers.contains(device.id) }, set: { on in
                                    if on { draft.readers.insert(device.id) } else { draft.readers.remove(device.id) }
                                }))
                            }
                            if !draft.readers.isEmpty { Button("Закрыть доступ всем") { draft.readers.removeAll() } }
                        } footer: {
                            Text("Только во время публикации. Выбранные устройства смогут видеть активные списки, запрашивать DNS и обнаруживать поддомены. Новые адреса могут потребовать одобрения Headscale.")
                        }
                    }.navigationTitle("Доступ к спискам")
                } label: { LabeledContent("Доступ к спискам", value: draft.readers.isEmpty ? "Закрыт" : "\(draft.readers.count)") }
            }
            if !draft.lists.isEmpty {
                LabeledContent("Выбрано списков", value: String(draft.lists.filter(\.selected).count))
            }
        } header: { Text("Публикация маршрутов") } footer: {
            Text("До 1024 активных доменов и IPv4. После проверки DNS — до 256 маршрутов вместе с локальными сетями. IPv6 хранится для экспорта. Выход через текущую сеть устройства без Exit Node.")
            if draft.sharePublic {
                Text("Общие IP могут затронуть другие сайты. Проверьте одобрение в Headscale. Если системный DNS указывает на телефон или Tailscale, используется резервный DNS Cloudflare.")
            }
        }
    }

    private var changes: some View {
        Section {
            if !formError.isEmpty { Text(formError).foregroundStyle(.red) }
            Button("Проверить и применить") {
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
