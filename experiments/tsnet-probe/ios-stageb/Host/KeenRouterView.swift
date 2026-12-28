#if os(iOS)
import SwiftUI

@MainActor
final class ZKeenManager: ObservableObject {
    let api: ZKeenClient
    private weak var vpn: H2TVPNController?
    private var work: Task<Void, Never>?
    private(set) var account = ""
    // Only authorize a decision for a trial returned by an action in this
    // session. Another administrator may use the same local router identity.
    private(set) var issued: [String: ZKeen.Trial] = [:]
    @Published var refreshInBackground = false
    @Published var signedIn = false
    @Published var busy = false
    @Published var errorText = ""
    @Published var notice = ""
    @Published var fleet: ZKeen.Fleet?
    @Published var dashboard: ZKeen.Dashboard?
    @Published var widget = false

    init(vpn: H2TVPNController, endpoint: ZRouterEndpoint) {
        self.vpn = vpn
        api = ZKeenClient(endpoint: endpoint) { [weak vpn] in
            guard let vpn else { return false }
            return vpn.running && !vpn.providerUnavailable &&
                endpoint.matches(vpn.devices, server: vpn.configuredServerAddress, owner: vpn.connectedIP)
        }
    }

    func run(_ job: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        errorText = ""
        notice = ""
        work = Task { @MainActor in
            defer {
                work = nil
                busy = false
                signedIn = api.signedIn
                if !signedIn { fleet = nil; dashboard = nil; widget = false; account = ""; setBackground(false) }
            }
            do { try await job() }
            catch is CancellationError { errorText = "Операция прервана. Проверьте состояние перед продолжением." }
            catch let failure as ZKeenError { errorText = failure.localizedDescription }
            catch { errorText = ZKeenError.unavailable.localizedDescription }
        }
    }

    func beginTransfer() -> ZTransferTime {
        let transfer = work
        return ZTransferTime { transfer?.cancel() }
    }

    func login(_ name: String, _ password: String, _ code: String) async throws {
        try await api.login(name, password, code)
        issued = [:]
        account = name
    }

    func setBackground(_ enabled: Bool) {
        refreshInBackground = enabled && widget && signedIn
        if refreshInBackground {
            if !ZRouterRefresh.shared.schedule(self) {
                refreshInBackground = false
                errorText = "iOS не разрешила фоновое обновление. Проверьте настройки приложения."
            }
        } else { ZRouterRefresh.shared.detach(self) }
    }

    func verifySelection() async throws {
        guard api.signedIn, let vpn, let old = fleet else { throw ZKeenError.expired }
        try await vpn.validateRouter(api.endpoint)
        let current: ZKeen.Fleet = try await api.read("fleet")
        guard current.realm == old.realm else { throw ZKeenError.changed }
        _ = try current.verified(for: api.endpoint)
    }

    func backgroundRead() async throws {
        guard widget, refreshInBackground, signedIn, !busy, api.signedIn, let vpn, let old = fleet else {
            throw ZKeenError.expired
        }
        busy = true
        defer {
            busy = false
            if !api.signedIn { signedIn = false; fleet = nil; widget = false; account = ""; setBackground(false) }
        }
        try await vpn.validateRouter(api.endpoint)
        guard refreshInBackground else { throw CancellationError() }
        let view: ZKeen.Fleet = try await api.read("fleet")
        try Task.checkCancellation()
        guard view.realm == old.realm, widget, refreshInBackground, api.signedIn else { throw ZKeenError.changed }
        fleet = try view.verified(for: api.endpoint)
        setWidget(true)
    }

    func refresh() async throws {
        if api.role == "viewer" {
            let info: ZKeen.Dashboard = try await api.read("dashboard")
            dashboard = info
        } else {
            let view: ZKeen.Fleet = try await api.read("fleet")
            fleet = try view.verified(for: api.endpoint)
            if widget { setWidget(true) }
        }
    }

    func setWidget(_ enabled: Bool) {
        do {
            if enabled, let fleet {
                let rows = fleet.routers.enumerated().map { index, router in
                    let name = router.name.isEmpty || router.name.contains(router.ip) ? "Роутер \(index + 1)" : String(router.name.prefix(48))
                    return ZRoutersSnapshot.Row(name: name, online: router.online, accessible: router.accessible,
                                                temperature: router.report?.degrees, alerts: router.report?.alerts ?? 0)
                }
                try ZHSWidgetStore.updateRouters(.init(date: Date(), rows: rows))
                widget = true
            } else {
                try ZHSWidgetStore.updateRouters(nil)
                widget = false
                setBackground(false)
            }
        } catch { errorText = "Проверьте App Groups и разблокируйте устройство." }
    }

    func perform(_ plan: ZKeen.Plan, trialFor router: String? = nil) async throws {
        guard signedIn, api.signedIn, api.role == "owner" || api.role == "admin" else { throw ZKeenError.forbidden }
        if let router { issued[router] = nil }
        let start: ZKeen.Operation = try await api.read("actions/apply", ["plan_id": plan.id])
        guard ZKeen.hex(start.id, 24) else { throw ZKeenError.pending }
        for _ in 0..<45 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let current: ZKeen.Operation = try await api.read("jobs/" + start.id)
            guard current.id == start.id else { throw ZKeenError.invalid }
            if current.state == "done" {
                if let router, plan.action == "fleet-control" { issued[router] = current.trial }
                notice = "Команда выполнена."
                return
            }
            if current.state != "running" { throw ZKeenError.pending }
        }
        throw ZKeenError.pending
    }
}

struct ZKeenFeedback: View {
    @ObservedObject var manager: ZKeenManager
    var body: some View {
        if manager.busy { ProgressView("Обмен с панелью") }
        if !manager.errorText.isEmpty { Text(manager.errorText).foregroundStyle(.orange) }
        if !manager.notice.isEmpty { Text(manager.notice).foregroundStyle(.secondary) }
    }
}

struct ZNativePanel: View {
    @ObservedObject var vpn: H2TVPNController
    @StateObject private var manager: ZKeenManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var name = ""
    @State private var password = ""
    @State private var otp = ""

    init(vpn: H2TVPNController, endpoint: ZRouterEndpoint) {
        self.vpn = vpn
        _manager = StateObject(wrappedValue: ZKeenManager(vpn: vpn, endpoint: endpoint))
    }

    private var active: Bool {
        vpn.running && !vpn.providerUnavailable &&
            manager.api.endpoint.matches(vpn.devices, server: vpn.configuredServerAddress, owner: vpn.connectedIP)
    }

    var body: some View {
        NavigationStack {
            Form {
                ZKeenFeedback(manager: manager)
                if manager.signedIn { summary } else { login }
            }
            .disabled(manager.busy)
            .navigationTitle("\(manager.api.endpoint.ip):\(manager.api.endpoint.port)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .task(id: manager.signedIn && manager.widget && scene == .active) {
                guard manager.signedIn, manager.widget, scene == .active else { return }
                while !Task.isCancelled {
                    let interval: UInt64 = ProcessInfo.processInfo.isLowPowerModeEnabled ? 180 : 60
                    do { try await Task.sleep(nanoseconds: interval * 1_000_000_000) } catch { return }
                    guard !Task.isCancelled, scene == .active else { return }
                    if manager.widget && !manager.busy && manager.errorText.isEmpty {
                        manager.run { try await manager.refresh() }
                    }
                }
            }
        }
        .onChange(of: active, initial: true) { _, ok in
            if !ok { manager.api.close(); dismiss() }
        }
        .onDisappear { manager.setBackground(false); manager.api.close() }
    }

    private var login: some View {
        Section {
            TextField("Имя пользователя", text: $name)
                .textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.username)
            SecureField("Пароль", text: $password).textContentType(.password)
            SecureField("Код 2FA, если включён", text: $otp)
                .textContentType(.oneTimeCode).keyboardType(.numberPad)
            Button("Войти") {
                manager.run {
                    defer { password = ""; otp = "" }
                    try await manager.login(name.trimmingCharacters(in: .whitespaces), password, otp)
                    password = ""; otp = ""
                    try await manager.refresh()
                }
            }.disabled(name.isEmpty || password.isEmpty)
        } header: { Text("Локальная учётная запись TailscaleKeen") }
        footer: { Text("Проверьте адрес роутера. Сеанс действует до закрытия окна. При смене сети VPN вход потребуется повторить.") }
    }

    @ViewBuilder private var summary: some View {
        if let page = manager.dashboard {
            Section("Только просмотр") {
                LabeledContent("Панель", value: page.panel_version ?? "—")
                LabeledContent("Tailscale", value: page.tailscale.version ?? "—")
                LabeledContent("Состояние", value: page.tailscale.backend_state ?? "—")
            }
        }
        if let fleet = manager.fleet {
            Section("Роутеры · \(fleet.routers.count)") {
                ForEach(fleet.routers) { router in
                    NavigationLink {
                        ZKeenRouterDetail(manager: manager, initial: router, realm: fleet.realm)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(router.title)
                                Text(router.statusText).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let temp = router.report?.degrees { Text("\(temp)°").monospacedDigit() }
                            if let alerts = router.report?.alerts, alerts > 0 {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            }
                        }
                    }.disabled(!router.accessible)
                }
                if fleet.truncated == true { Text("Панель вернула часть роутеров.").font(.footnote) }
                if manager.api.role == "owner" {
                    NavigationLink {
                        ZKeenGeoView(manager: manager, realm: fleet.realm, origin: fleet.origin)
                    } label: {
                        Label("GeoSite и GeoIP · " + fleet.origin.title, systemImage: "globe")
                    }
                }
                NavigationLink { ZKeenUSB(manager: manager) } label: {
                    Label("USB · " + fleet.origin.title, systemImage: "externaldrive")
                }
            }
            Section {
                Toggle("Показывать на виджете", isOn: Binding(get: { manager.widget }, set: manager.setWidget))
                    .disabled(ZHSWidgetStore.routersURL == nil)
                if manager.widget {
                    Toggle("Обновлять в фоне", isOn: Binding(get: { manager.refreshInBackground }, set: manager.setBackground))
                    Text("Время запуска выбирает iOS. Нужен активный сеанс панели и подключённый VPN. При закрытии окна или завершении приложения фоновый доступ прекращается.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !manager.widget { Button("Очистить виджет") { manager.setWidget(false) } }
            } footer: {
                Text("При открытом списке сводка обновляется раз в минуту, в режиме энергосбережения раз в три минуты. Через 15 минут она устаревает. Для виджета нужна общая группа App Groups.")
            }
        }
        Button("Обновить") { manager.run { try await manager.refresh() } }
    }
}

private struct ZKeenRouterDetail: View {
    @ObservedObject var manager: ZKeenManager
    let initial: ZKeen.Router
    let realm: String
    @State private var detail: ZKeen.Router?
    @State private var control: ZKeen.Control?
    @State private var plan: ZKeen.Plan?
    @State private var purpose = ""
    private var local: Bool { initial.id == manager.api.endpoint.id }
    private var scope: [String: Any] { ["source": initial.id, "realm": realm] }

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            Button("Обновить состояние") { manager.run { try await load() } }
            if let report = (detail ?? initial).report {
                Section("Состояние") {
                    LabeledContent("Панель", value: (detail ?? initial).version)
                    LabeledContent("Tailscale", value: report.client_version)
                    LabeledContent("Время работы", value: "\(report.uptime / 3600) ч \(report.uptime / 60 % 60) мин")
                    if let temp = report.degrees { LabeledContent("Температура", value: "\(temp) °C") }
                    if let memory = report.memory { LabeledContent("Память", value: "\(memory)%") }
                    if let load = report.load1 { LabeledContent("Нагрузка", value: String(format: "%.2f", load)) }
                    LabeledContent("Exit Node", value: report.exit_advertised ? "Раздача" : report.exit_selected ? "Приём" : "Выкл.")
                    DisclosureGroup("Маршруты · \(report.route_count)") {
                        ForEach(report.routes ?? [], id: \.self) { Text($0).font(.footnote.monospaced()) }
                    }
                }
            }
            if local {
                NavigationLink { ZKeenHistory(manager: manager, routerName: initial.title) } label: {
                    Label("История нагрузки и трафика", systemImage: "chart.xyaxis.line")
                }
                if control?.pending == nil && (manager.api.role == "admin" || manager.api.role == "owner") {
                    NavigationLink { ZKeenCatalogView(manager: manager, router: initial.title) } label: {
                        Label("Редактировать списки роутера", systemImage: "list.bullet.rectangle")
                    }
                }
            }
            if let router = detail, let report = router.report {
                if let pending = control?.pending {
                    trial(pending)
                } else if let control {
                    settings(control)
                } else if local && !ZKeen.supportsLocalTrial(router.version) {
                    Section("Безопасное изменение сети") {
                        Text("Для изменения DNS и маршрутов с автоматическим откатом обновите панель до 7.0.0 или новее.")
                    }
                }
                clients(router, report)
            }
        }
        .navigationTitle(initial.title).navigationBarTitleDisplayMode(.inline)
        .onAppear { manager.run { try await load() } }
        .alert(item: $plan) { preview in
            let changes = preview.changes.map { "\($0.name) · \($0.before) → \($0.after)" }
            let message = ([preview.message ?? ""] + changes).filter { !$0.isEmpty }.joined(separator: "\n")
            return Alert(title: Text(purpose + " · " + initial.title), message: Text(message),
                         primaryButton: .default(Text("Применить")) {
                manager.run {
                    detail = nil; control = nil
                    try await manager.perform(preview, trialFor: initial.id)
                    try await load()
                }
            }, secondaryButton: .cancel(Text("Отмена")) {
                manager.run { let _: ZKeen.Acknowledgement = try await manager.api.read("actions/cancel", ["plan_id": preview.id]) }
            })
        }
    }

    private func load() async throws {
        control = nil
        detail = nil
        let current: ZKeen.Router = try await manager.api.read("fleet-read", scope)
        guard current.id == initial.id, current.ip == initial.ip, current.accessible else { throw ZKeenError.changed }
        detail = current
        if (local && ZKeen.supportsLocalTrial(current.version)) || (!local && current.role == "admin") {
            let config: ZKeen.Control = try await manager.api.read("fleet-control", scope)
            guard config.source == initial.id, !config.revision.isEmpty else { throw ZKeenError.changed }
            control = config
        }
    }

    private func preview(_ action: String, _ params: [String: Any], _ title: String) {
        manager.run {
            let proposed: ZKeen.Plan = try await manager.api.read("actions/plan", ["action": action, "params": params])
            if action == "fleet-control" {
                guard proposed.changes.first?.name == "Роутер", proposed.changes.first?.after == initial.ip,
                      proposed.changes.count >= 2 else { throw ZKeenError.changed }
            }
            purpose = title
            plan = try proposed.checked(action)
        }
    }

    private func command(_ action: String, _ values: [String: Any], _ title: String) {
        // Never fall back to unguarded local settings when trial support is absent.
        if let config = control, config.pending == nil {
            var params = scope
            params["revision"] = config.revision
            params["action"] = action
            params["values"] = values
            preview("fleet-control", params, title)
        }
    }

    @ViewBuilder private func settings(_ config: ZKeen.Control) -> some View {
        Section {
            let dns = config.network.settings.accept_dns
            let routes = config.network.settings.accept_routes
            Button(dns ? "Отключить DNS Tailscale" : "Принимать DNS Tailscale") {
                command("settings", ["accept_dns": !dns], "DNS Tailscale")
            }
            Button(routes ? "Отключить приём маршрутов" : "Принимать маршруты") {
                command("settings", ["accept_routes": !routes], "Маршруты Tailscale")
            }
        } header: { Text("Настройки роутера") }
        footer: { Text("Проверьте доступ к роутеру и подтвердите связь в течение двух минут. Без подтверждения панель вернёт настройки.") }
        if let control {
            if let lists = control.network.lists, !lists.isEmpty {
                Section("Публикация списков") {
                    ForEach(lists) { item in
                        Button {
                            command("list", ["id": item.id, "enabled": !item.enabled], item.name)
                        } label: {
                            LabeledContent(item.name, value: item.enabled ? "Выключить" : "Включить")
                        }.disabled(!item.available)
                    }
                }
            }
            if let access = control.network.access, let devices = control.network.devices {
                ZKeenGroups(manager: manager, target: initial.id, realm: realm, access: access,
                            devices: devices, command: command).id(control.revision)
            }
            if !local {
                Section("Обслуживание") {
                    Button("Создать резервную копию") { command("backup", [:], "Создать копию") }
                    Button("Перезапустить Tailscale") { command("restart-client", [:], "Перезапустить Tailscale") }
                    Button("Перезапустить панель") { command("restart-panel", [:], "Перезапустить панель") }
                }
            }
        }
    }

    private func trial(_ pending: ZKeen.Trial) -> some View {
        Section("Проверка связи") {
            if pending.matches(manager.issued[initial.id]) {
                Text("На момент проверки до отката оставалось \(pending.seconds) с. Убедитесь, что сеть доступна.")
                Button("Сохранить изменения") { decide(pending.id, "confirm") }
                Button("Вернуть прежние настройки") { decide(pending.id, "undo") }
            } else {
                Text(pending.failed ? "Откат не подтверждён. Откройте панель роутера." : "Откройте панель, где было начато изменение. В этом сеансе подтверждение недоступно.")
            }
        }
    }

    private func decide(_ id: String, _ decision: String) {
        manager.run {
            // Re-read over the current connection before accepting a trial. The
            // server remains responsible for expiry if the phone loses access.
            try await load()
            guard let trial = control?.pending, trial.id == id, trial.matches(manager.issued[initial.id])
            else { throw ZKeenError.changed }
            var params = scope
            params["id"] = id; params["decision"] = decision
            let reply: ZKeen.Acknowledgement = try await manager.api.read("fleet-decision", params)
            guard reply.ok else { throw ZKeenError.pending }
            try await load()
        }
    }

    private func clients(_ router: ZKeen.Router, _ report: ZKeen.Report) -> some View {
        Section("Клиенты · \(report.client_count ?? 0)") {
            if report.clients_error == true { Text("Список клиентов недоступен") }
            ForEach(Array((report.clients ?? []).enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading) {
                    let name = item.name.isEmpty ? item.mac : item.name
                    Text(name)
                    Text([item.online ? "В сети" : "Не в сети", item.ip, item.segment].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(.secondary)
                    if router.canWake, !item.online, let target = item.wake {
                        Button("Разбудить по сети") {
                            var params: [String: Any] = local ? [:] : scope
                            params["target"] = target
                            preview(local ? "wake" : "fleet-wake", params, "Разбудить " + name)
                        }.buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}
#endif
