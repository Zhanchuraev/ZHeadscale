import SwiftUI

struct H2TAdminFeedback: View {
    @EnvironmentObject var admin: H2TAdminStore
    var body: some View {
        if !admin.errorMessage.isEmpty {
            Section {
                Label(admin.errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red).textSelection(.enabled)
            }
        }
        if !admin.refreshError.isEmpty {
            Section {
                Label(admin.refreshError, systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
                Button("Обновить данные") { admin.refresh(force: true) }
                    .disabled(admin.busy)
            } header: { Text("Данные могут быть устаревшими") }
        }
        if !admin.notice.isEmpty {
            Section { Label(admin.notice, systemImage: "checkmark.circle.fill").foregroundStyle(.primary, .green) }
        }
    }
}

struct H2TAdminAccessView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @State private var server = ""
    @State private var key = ""
    @State private var remove = false
    @FocusState private var keyFocused: Bool
    @State private var connecting = false
    var body: some View {
        List {
            Section {
                TextField("https://server.example", text: $server)
                    .h2tInput(url: true)
                    .accessibilityLabel("HTTPS-адрес управления")
                    .disabled(connecting)
                SecureField(admin.enabled ? "Новый ключ API" : "Ключ API администратора", text: $key)
                    .h2tInput().focused($keyFocused)
                    .privacySensitive()
                    .disabled(connecting)
                Button {
                    keyFocused = false
                    connecting = true
                    Task {
                        defer { connecting = false }
                        if await admin.connect(server: server, key: key) { key = "" }
                    }
                } label: {
                    if connecting { ProgressView("Проверяю доступ…") }
                    else { Label(admin.enabled ? "Обновить доступ" : "Проверить и подключить", systemImage: "key.fill") }
                }
                .disabled(admin.busy || connecting || server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: { Text("Сервер Headscale") } footer: {
                Text("Ключ хранится в Связке ключей. Для обычного подключения VPN он не нужен.")
            }
            if admin.enabled {
                Section {
                    Label("Доступ администратора включён", systemImage: "checkmark.shield.fill")
                    Text(admin.server).font(.footnote).foregroundStyle(.secondary)
                    Button("Убрать доступ администратора", role: .destructive) { remove = true }
                        .disabled(admin.busy)
                }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Доступ администратора")
        .onAppear {
            let address = admin.suggestedManagementAddress
            if server.isEmpty { server = address.isEmpty ? controlURL : address }
        }
        .onDisappear { key = "" }
        .confirmationDialog("Удалить сохранённый ключ администратора?", isPresented: $remove, titleVisibility: .visible) {
            Button("Убрать доступ администратора", role: .destructive) { admin.disconnect() }
        } message: { Text("Раздел управления станет недоступен. Регистрация устройства и VPN сохранятся.") }
    }
}

struct H2TAdminOverviewView: View {
    @EnvironmentObject var admin: H2TAdminStore
    var body: some View {
        List {
            Section {
                H2TLabelRow("Зарегистрированные устройства", value: String(admin.nodes.count))
                H2TLabelRow("В сети", value: String(admin.nodes.filter { $0.online == true }.count))
                H2TLabelRow("Пользователи", value: String(admin.users.count))
                NavigationLink { H2TApproveDeviceView() } label: {
                    Label("Подтвердить устройство", systemImage: "plus.circle.fill")
                }
            }
            Section("Пользователи") {
                let counts = admin.nodes.reduce(into: [String: Int]()) { result, node in
                    if let id = node.user?.id { result[id, default: 0] += 1 }
                }
                ForEach(admin.users) { user in
                    H2TLabelRow(user.title, value: "Устройств · \(counts[user.id, default: 0])")
                }
            }
            Section {
                Text("Откройте устройство, чтобы изменить теги, маршруты и срок действия.")
                Text("Чтобы подтвердить новое устройство, вставьте его ссылку регистрации.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Обновить данные сервера") { admin.refresh(force: true) }.disabled(admin.busy)
                NavigationLink("Подключение администратора") { H2TAdminAccessView() }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Управление")
        .refreshable { await admin.refreshNow() }
        .onAppear { admin.refresh() }
    }
}

struct H2TApproveDeviceView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @AppStorage("headscaleControlURL") private var controlURL = H2TConfig.defaultControlURL
    @State private var request = ""
    @State private var owner = ""
    @State private var confirmation = false
    @State private var problem = ""
    private func authID() throws -> String {
        try H2THeadscaleAdminAPI.registrationID(request,
            allowedServers: [admin.server, controlURL])
    }
    var body: some View {
        List {
            Section {
                h2tAdminTextField("Ссылка регистрации или запрос", text: $request)
                    .h2tInput()
                    .privacySensitive()
                Picker("Владелец", selection: $owner) {
                    Text("Выберите пользователя").tag("")
                    ForEach(admin.users.filter { !($0.name ?? "").isEmpty }) { user in Text(user.title).tag(user.name ?? "") }
                }
                Button("Проверить регистрацию") {
                    do { _ = try authID(); problem = ""; confirmation = true }
                    catch { problem = error.localizedDescription }
                }.disabled(admin.busy || !admin.refreshError.isEmpty || owner.isEmpty || request.isEmpty
                           || !admin.users.contains(where: { $0.name == owner }))
            } footer: {
                Text("Начните вход на новом устройстве и вставьте сюда ссылку регистрации Headscale. После подтверждения действуют правила доступа вашего сервера.")
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            H2TAdminFeedback()
        }
        .navigationTitle("Подтвердить устройство")
        .onChange(of: admin.notice) { _, value in
            if value == "Регистрация устройства подтверждена." { request = ""; owner = "" }
        }
        .confirmationDialog("Подтвердить эту регистрацию?", isPresented: $confirmation, titleVisibility: .visible) {
            Button("Подтвердить устройство") {
                do {
                    let id = try authID()
                    guard !owner.isEmpty, admin.users.contains(where: { $0.name == owner }) else {
                        problem = "Список пользователей изменился. Выберите владельца заново."
                        return
                    }
                    let selectedOwner = owner
                    admin.perform("Регистрация устройства подтверждена.") { try await $0.approveRegistration(authID: id, user: selectedOwner) }
                } catch { problem = error.localizedDescription }
            }
        } message: { Text("Устройство будет зарегистрировано на пользователя \(owner). Подтверждайте только знакомое устройство.") }
    }
}

struct H2TAdminDeviceView: View {
    @EnvironmentObject var admin: H2TAdminStore
    let nodeID: String
    let currentIPs: [String]
    @State private var rename = ""
    @State private var tags = ""
    @State private var selectedRoutes = Set<String>()
    @State private var action = ""
    @State private var confirm = false
    @State private var baseline: AdminDraft?
    private var currentDraft: AdminDraft? { node.map(AdminDraft.init) }
    private var stale: Bool { currentDraft != baseline }
    private var cannotApply: Bool { admin.busy || !admin.refreshError.isEmpty || stale }
    private var tagValues: [String] {
        tags.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }
    private var trimmedName: String { rename.trimmingCharacters(in: .whitespacesAndNewlines) }

    private struct AdminDraft: Equatable {
        let name: String
        let tags: Set<String>
        let routes: Set<String>

        init(_ node: H2TAdminNode) {
            name = node.title
            tags = Set(node.tags ?? [])
            routes = Set(node.approvedRoutes ?? [])
        }
    }

    private func reloadDraft() {
        baseline = currentDraft
        rename = node?.title ?? ""
        tags = (node?.tags ?? []).joined(separator: ", ")
        selectedRoutes = Set(node?.approvedRoutes ?? [])
        confirm = false
    }

    private func mergeDraft(_ next: AdminDraft?) {
        guard let old = baseline, let next else { reloadDraft(); return }
        // Keep edits for other sections when a save or a background refresh lands.
        guard (old.routes == next.routes || selectedRoutes == old.routes || selectedRoutes == next.routes),
              (old.tags == next.tags || Set(tagValues) == old.tags || Set(tagValues) == next.tags),
              (old.name == next.name || trimmedName == old.name || trimmedName == next.name) else {
            confirm = false
            return
        }
        if old.name != next.name { rename = next.name }
        if old.tags != next.tags { tags = next.tags.sorted().joined(separator: ", ") }
        if old.routes != next.routes { selectedRoutes = next.routes }
        baseline = next
        confirm = false
    }
    private var node: H2TAdminNode? { admin.nodes.first { $0.id == nodeID } }
    private var thisDevice: Bool { !Set(node?.ipAddresses ?? []).isDisjoint(with: Set(currentIPs)) }
    private func dateText(_ raw: String) -> String {
        if raw.hasPrefix("0001-") { return "Никогда" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
        return date?.formatted(date: .abbreviated, time: .shortened) ?? raw
    }
    private var routeSummary: String {
        let current = Set(node?.approvedRoutes ?? [])
        let granted = selectedRoutes.subtracting(current).sorted()
        let removed = current.subtracting(selectedRoutes).sorted()
        var lines: [String] = []
        if !granted.isEmpty { lines.append("Одобрить " + granted.joined(separator: ", ")) }
        if !removed.isEmpty { lines.append("Отозвать " + removed.joined(separator: ", ")) }
        return lines.joined(separator: "\n\n")
    }
    private func review(_ name: String) { action = name; confirm = true }
    private func perform() {
        guard !cannotApply, node != nil else { return }
        let id = nodeID
        switch action {
        case "Переименовать":
            let value = rename.trimmingCharacters(in: .whitespacesAndNewlines)
            admin.perform("Устройство переименовано.") { try await $0.rename(id, to: value) }
        case "Сохранить теги":
            let values = Set(tagValues).sorted()
            admin.perform("Теги устройства обновлены.") { try await $0.setTags(id, tags: values) }
        case "Сохранить одобрение маршрутов":
            let values = selectedRoutes.sorted()
            admin.perform("Одобрение маршрутов обновлено.") { try await $0.approveRoutes(id, routes: values) }
        case "Завершить срок действия": admin.perform("Срок действия устройства завершён. Войдите снова.") { try await $0.expire(id) }
        case "Удалить устройство": admin.perform("Устройство удалено из Headscale.") { try await $0.delete(id) }
        default: break
        }
    }
    var body: some View {
        List {
            if let node {
                if stale {
                    Section {
                        Label("На сервере изменились те же настройки. Загрузите их перед сохранением.", systemImage: "arrow.triangle.2.circlepath")
                        Button("Загрузить с сервера и сбросить правки") { reloadDraft() }
                            .disabled(admin.busy)
                    }
                }
                Section("Устройство") {
                    H2TLabelRow("Имя", value: node.title)
                    H2TLabelRow("Владелец", value: node.user?.title ?? "Устройство с тегом")
                    H2TLabelRow("Состояние", value: node.online == true ? "В сети" : "Не в сети")
                    ForEach(node.ipAddresses ?? [], id: \.self) { Text($0).font(.footnote.monospaced()).textSelection(.enabled) }
                    if thisDevice { Label("Это устройство", systemImage: "person.crop.circle.badge.checkmark") }
                    if let seen = node.lastSeen { H2TLabelRow("Последняя активность", value: dateText(seen)) }
                    if let expiry = node.expiry { H2TLabelRow("Срок действия", value: dateText(expiry)) }
                }
                Section("Переименовать") {
                    TextField("Имя узла", text: $rename).h2tInput()
                    Button("Переименовать устройство") { review("Переименовать") }.disabled(cannotApply || trimmedName.isEmpty || trimmedName == node.title)
                }
                Section {
                    h2tAdminTextField("tag:example, tag:another", text: $tags)
                        .h2tInput()
                    Button("Сохранить теги") { review("Сохранить теги") }
                        .disabled(cannotApply || tagValues.isEmpty || Set(tagValues) == Set(node.tags ?? []))
                } header: { Text("Теги") } footer: { Text("Выберите хотя бы один разрешённый тег. После добавления тега устройство будет привязано к тегу. Вернуть привязку к пользователю через этот сервер нельзя.") }
                Section {
                    let choices = Set((node.availableRoutes ?? []) + (node.approvedRoutes ?? [])).sorted()
                    if choices.isEmpty { Text("Устройство не объявляет маршруты.").foregroundStyle(.secondary) }
                    ForEach(choices, id: \.self) { route in
                        Toggle(route, isOn: Binding(get: { selectedRoutes.contains(route) }, set: { value in
                            if value { selectedRoutes.insert(route) } else { selectedRoutes.remove(route) }
                        })).disabled(admin.busy)
                    }
                    if !choices.isEmpty {
                        Button("Сохранить маршруты") { review("Сохранить одобрение маршрутов") }
                            .disabled(cannotApply || selectedRoutes == Set(node.approvedRoutes ?? []))
                    }
                } header: { Text("Одобрение маршрутов") } footer: { Text("Маршруты 0.0.0.0/0 и ::/0 включают режим Exit Node. Остальные маршруты открывают доступ к указанным сетям.") }
                Section {
                    Button("Завершить срок действия", role: .destructive) { review("Завершить срок действия") }.disabled(cannotApply)
                    Button("Удалить устройство", role: .destructive) { review("Удалить устройство") }.disabled(cannotApply)
                } footer: { Text(thisDevice ? "Изменение или удаление регистрации может отключить это устройство от сети." : "После завершения срока действия потребуется повторный вход. Удаление завершает регистрацию в Headscale.") }
            } else { Text("Устройство больше не отображается в списке управления.") }
            H2TAdminFeedback()
        }
        .navigationTitle(node?.title ?? "Управление устройством")
        .onAppear { if baseline == nil { reloadDraft() } }
        .onChange(of: currentDraft) { _, next in mergeDraft(next) }
        .alert("Действие не выполнено", isPresented: Binding(
            get: { !admin.errorMessage.isEmpty },
            set: { if !$0 { admin.errorMessage = "" } })) {
                Button("OK") { admin.errorMessage = "" }
            } message: { Text(admin.errorMessage) }
        .confirmationDialog("\(action) · \(node?.title ?? "Устройство")?", isPresented: $confirm, titleVisibility: .visible) {
            Button(action, role: action == "Удалить устройство" || action == "Завершить срок действия" ? .destructive : nil) { perform() }
        } message: {
            Text(action == "Удалить устройство" ? "Регистрация будет удалена. Устройству потребуется зарегистрироваться снова." : action == "Сохранить теги" ? "Теги могут изменить сетевой доступ. Устройство перейдёт с пользователя на тег, отмена через этот сервер недоступна." : action == "Завершить срок действия" ? "Устройство отключится. Для нового подключения потребуется войти снова." : action == "Переименовать" ? "Изменить имя устройства в Headscale и DNS?" : routeSummary)
        }
    }
}

struct H2TManagedDevicesView: View {
    @EnvironmentObject var admin: H2TAdminStore
    @ObservedObject var vpn: H2TVPNController
    @State private var search = ""
    @State private var onlineOnly = false

    private var filtered: [H2TAdminNode] {
        let terms = search.split(whereSeparator: \.isWhitespace).map(String.init)
        return admin.nodes.filter { node in
            if onlineOnly && node.online != true { return false }
            if terms.isEmpty { return true }
            let labels = [node.title, node.name, node.user?.title, node.user?.name].compactMap { $0 }
            let fields = labels + (node.ipAddresses ?? []) + (node.tags ?? [])
            return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
        }
    }

    private var peersByAddress: [String: H2TDevice] {
        var index: [String: H2TDevice] = [:]
        for peer in vpn.devices {
            for address in peer.ips where index[address] == nil { index[address] = peer }
        }
        return index
    }

    var body: some View {
        let matches = filtered
        let peers = peersByAddress
        List {
            Section {
                Toggle("Только в сети", isOn: $onlineOnly)
            } footer: {
                Text("Показано \(matches.count) из \(admin.nodes.count) · В сети \(admin.nodes.filter { $0.online == true }.count)")
            }
            if matches.isEmpty {
                if admin.busy {
                    ProgressView("Обновляю список…")
                } else if admin.refreshError.isEmpty {
                    Section {
                        if search.isEmpty && !onlineOnly {
                            Label("Пока нет зарегистрированных устройств", systemImage: "desktopcomputer")
                        } else {
                            Label("Нет совпадений", systemImage: "magnifyingglass")
                            Button("Сбросить фильтры") { search = ""; onlineOnly = false }
                        }
                    }
                }
            } else {
                Section("Устройства") {
                    ForEach(matches) { node in
                        let peer = (node.ipAddresses ?? []).lazy.compactMap { peers[$0] }.first
                        NavigationLink {
                            if let peer {
                                H2TPeerDetailView(vpn: vpn, device: peer)
                            } else { H2TAdminDeviceView(nodeID: node.id, currentIPs: [vpn.connectedIP]) }
                        } label: {
                            deviceRow(node, symbol: peer?.symbol ?? "desktopcomputer")
                        }
                    }
                }
            }
            H2TAdminFeedback()
        }
        .navigationTitle("Устройства")
        .h2tSearchable(text: $search, prompt: "Имя, IP, владелец или тег")
        .refreshable {
            vpn.refreshDevices()
            await admin.refreshNow()
        }
        .onAppear { admin.refresh() }
    }

    private func deviceRow(_ node: H2TAdminNode, symbol: String) -> some View {
        HStack(spacing: 12) {
            #if os(iOS)
            ZTile(symbol).accessibilityHidden(true)
            #else
            Image(systemName: symbol).foregroundStyle(.blue).accessibilityHidden(true)
            #endif
            VStack(alignment: .leading, spacing: 4) {
                Text(node.title).font(.headline)
                Text((node.ipAddresses?.first ?? "Нет адреса") + " · " + (node.user?.title ?? "Устройство с тегом"))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: node.online == true ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(node.online == true ? Color.green : Color.secondary)
                .accessibilityLabel(node.online == true ? "В сети" : "Не в сети")
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}


@ViewBuilder
private func h2tAdminTextField(_ title: String, text: Binding<String>) -> some View {
    if #available(iOS 16, macOS 13, *) {
        TextField(title, text: text, axis: .vertical)
    } else {
        TextField(title, text: text)
    }
}
