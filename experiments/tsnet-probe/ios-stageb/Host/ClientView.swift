#if os(iOS)
import NetworkExtension
import SwiftUI
import UIKit

/// Shared app mark. xtool ships AppIcon.png at bundle root. Asset-catalog
/// builds can still render the native fallback if the app icon isn't public.
struct ZAppMark: View {
    private static let artwork = UIImage(named: "AppIcon")
    let size: CGFloat

    var body: some View {
        Group {
            if let artwork = Self.artwork {
                Image(uiImage: artwork).resizable().interpolation(.high)
            } else {
                Image(systemName: "network").resizable().scaledToFit()
                    .padding(size * 0.18).foregroundStyle(.white)
                    .background(LinearGradient(colors: [.blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
        .accessibilityHidden(true)
    }
}

/// A small raised native symbol, without a renderer or a per-frame animation.
struct ZTile: View {
    let symbol: String
    let color: Color
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    init(_ symbol: String, color: Color = H2TStyle.accent) {
        self.symbol = symbol
        self.color = color
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(.white)
            .frame(width: 32, height: 32)
            .background {
                shape.fill(color)
                    .overlay {
                        shape.fill(.black.opacity(contrast == .increased ? 0.44 : (scheme == .dark ? 0.32 : 0.04)))
                    }
                    .overlay {
                        if contrast != .increased {
                            shape.fill(LinearGradient(colors: [.white.opacity(0.20), .clear, .black.opacity(0.12)],
                                                      startPoint: .topLeading, endPoint: .bottomTrailing))
                            shape.strokeBorder(.white.opacity(0.20), lineWidth: 0.5)
                        }
                    }
            }
            .accessibilityHidden(true)
    }
}

private struct ZShortcutLabel: View {
    let title: String
    let symbol: String
    let value: String
    let color: Color
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: String, _ symbol: String, value: String = "", color: Color = H2TStyle.accent) {
        self.title = title
        self.symbol = symbol
        self.value = value
        self.color = color
    }

    var body: some View {
        HStack(spacing: 12) {
            if !typeSize.isAccessibilitySize { ZTile(symbol, color: color) }
            if value.isEmpty {
                Text(title)
            } else {
                LabeledContent {
                    Text(value).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } label: { Text(title).layoutPriority(1) }
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct ZRateLabel: View {
    let download: Bool
    let text: String
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                .symbolRenderingMode(.hierarchical)
                .font(.title2)
                .foregroundStyle(download ? H2TStyle.accent : H2TStyle.indigo)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(download ? "Приём" : "Отправка").font(.caption).foregroundStyle(.secondary)
                Text(text).font(.subheadline.weight(.semibold).monospacedDigit())
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ZPeerBadge: View {
    let device: H2TDevice

    var body: some View {
        let tone = device.online ? H2TStyle.accent : Color.secondary
        Image(systemName: device.symbol)
            .symbolRenderingMode(.hierarchical)
            .font(.title3.weight(.medium))
            .foregroundStyle(tone)
            .frame(width: 40, height: 40)
            .background(tone.opacity(0.11), in: Circle())
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: device.online ? "checkmark.circle.fill" : "minus.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, device.online ? Color.green : Color.secondary)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: Circle().inset(by: -1))
            }
            .accessibilityLabel(device.online ? "В сети" : "Не в сети")
    }
}

/// Keep the live state separate from pending preferences. In particular, an offline
/// exit must never appear as the gateway actually carrying traffic.
@MainActor
extension H2TVPNController {
    var currentNetwork: H2TProfileNetwork {
        if profileNetwork.hasPrefix("wifi:") { return .wifi(String(profileNetwork.dropFirst(5))) }
        if profileNetwork == "unknown-wifi" { return .wifi(nil) }
        return profileNetwork == "cellular" ? .cellular : .other
    }

    var chosenRoute: H2TProfileRoute {
        guard let document = profileDocument else { return H2TProfileRoute() }
        if currentNetwork == .wifi(nil), let saved = document.override,
           saved.networkKey?.hasPrefix("wifi:") == true { return saved.route }
        if !running, let saved = document.override { return saved.route }
        return document.selection(for: currentNetwork).route
    }

    var thisDevice: String { UIDevice.current.userInterfaceIdiom == .pad ? "Этот iPad" : "Этот iPhone" }

    var exitRequested: Bool {
        guard let stored = wifiGatewaySettings, stored["exit"] as? Bool == true else { return false }
        return stored["independentExit"] as? Bool == true || stored["enabled"] as? Bool == true
    }

    var offersExit: Bool { tunnelReady && exitNodeID.isEmpty && gatewayPhase == .exit }

    var routeSettling: Bool {
        running && profileStatus.isEmpty && profileError.isEmpty &&
            profileDocument.map { $0.revision.uuidString != appliedProfileRevision } == true
    }

    var exitSummary: String {
        if retryingConnection { return "Проверка…" }
        if providerUnavailable { return "Нет данных" }
        if running && !tunnelReady { return "Проверка…" }
        if offersExit { return thisDevice }
        if exitPaused { return "На паузе" }
        if exitRequested {
            if !running || gatewayPhase == .waiting { return "Пауза" }
            if gatewayPhase == .failed || gatewayPhase == .invalid { return "Проверьте" }
            return "Применение…"
        }
        if running && (profileExitUnavailable || recoveryExitUnavailable) { return "Недоступен" }
        if routeSettling { return "Применение…" }
        if !running { return chosenRoute.exitID == nil ? "Выкл." : "Сохранён" }
        if exitNodeID.isEmpty {
            if connectedIP.isEmpty || !managementError.isEmpty { return "Нет данных" }
            return chosenRoute.exitID == nil ? "Напрямую" : "Проверка…"
        }
        return devices.first { $0.id == exitNodeID }?.title ?? "Через Exit Node"
    }

    var sharingSummary: String {
        if retryingConnection { return "Проверка…" }
        if providerUnavailable { return "Нет данных" }
        guard let stored = wifiGatewaySettings, stored["enabled"] as? Bool == true else { return "Выкл." }
        guard running else { return "Пауза" }
        guard tunnelReady else { return "Проверка…" }
        switch gatewayPhase {
        case .advertising, .exit:
            guard !advertisedSubnet.isEmpty else { return "Ждёт сеть" }
            if stored["kind"] as? String == "ethernet" { return "Ethernet" }
            if let name = stored["ssid"] as? String, !name.isEmpty { return name }
            return "Wi-Fi"
        case .waiting: return "Ждёт сеть"
        case .applying: return "Проверка…"
        case .disabled: return "Выкл."
        case .invalid, .failed: return "Проверьте"
        }
    }
}

@MainActor
struct ZProviderNotice: View {
    @ObservedObject var vpn: H2TVPNController

    var body: some View {
        Section {
            if vpn.retryingConnection {
                ProgressView("Восстанавливаю связь с VPN…")
            } else {
                let message = vpn.providerUnavailable
                    ? "Нет ответа от VPN-расширения. Состояние подключения неизвестно."
                    : vpn.managementError
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Button("Повторить") { vpn.retryConnection() }.disabled(vpn.busy || vpn.savingAutoConnect)
                if vpn.running {
                    Button("Переподключить VPN") { vpn.reconnectProfile() }
                        .disabled(vpn.busy || vpn.retryingConnection || vpn.savingAutoConnect)
                }
            }
        } footer: {
            if vpn.running && !vpn.retryingConnection {
                Text("Если вы обновили приложение, переподключите VPN. Соединение ненадолго прервётся.")
            }
        }
    }
}

@MainActor
struct ZNetworkView: View {
    @ObservedObject var vpn: H2TVPNController
    let server: String
    @Binding var deviceName: String
    let connect: () -> Void
    let chooseServer: () -> Void
    @EnvironmentObject private var admin: H2TAdminStore
    @State private var query = ""
    @State private var copiedIP = ""
    @State private var copyRevision = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    private var pins = ZPinnedIDs()

    init(vpn: H2TVPNController, server: String, deviceName: Binding<String>,
         connect: @escaping () -> Void, chooseServer: @escaping () -> Void) {
        self.vpn = vpn
        self.server = server
        self._deviceName = deviceName
        self.connect = connect
        self.chooseServer = chooseServer
    }

    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    @State private var filter = ZDeviceFilter.all
    @State private var directory = ZDeviceDirectory()

    var body: some View {
        let input = ZDeviceQuery(devices: vpn.devices, aliases: admin.enabled ? admin.titlesByIP : [:],
                                 server: vpn.bookmarkScope, bookmarks: pins.bytes, text: searchTerm, filter: filter)
        List {
            if searchTerm.isEmpty || !vpn.running || vpn.providerUnavailable || vpn.retryingConnection {
                connection
                if !vpn.active && !vpn.busy, let failure = vpn.diagnosis {
                    Section("Последнее отключение VPN") {
                        Label(failure.title, systemImage: "stethoscope")
                        Text(failure.advice).font(.footnote)
                        if !failure.context.isEmpty {
                            Text(verbatim: failure.context).font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            Text(failure.date, style: .time)
                            Spacer()
                            Text(verbatim: failure.code)
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                }
                if (vpn.providerUnavailable || vpn.retryingConnection) {
                    ZProviderNotice(vpn: vpn)
                }
                shortcuts
            }
            if vpn.running && !vpn.providerUnavailable && !vpn.retryingConnection {
                deviceList
            }
        }
        .listStyle(.insetGrouped)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("ZHeadscale")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if vpn.running && !vpn.providerUnavailable && !vpn.retryingConnection {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Показывать", selection: $filter) {
                            ForEach(ZDeviceFilter.allCases, id: \.self) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                    } label: {
                        Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("Фильтр устройств")
                    .accessibilityValue(filter.rawValue)
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                NavigationLink {
                    ZSettingsView(vpn: vpn, server: server, deviceName: $deviceName, chooseServer: chooseServer)
                } label: {
                    Image(systemName: "gearshape").accessibilityLabel("Настройки")
                }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "Имя, IP или система")
        .refreshable {
            if vpn.providerUnavailable { vpn.retryConnection() }
            else if !vpn.retryingConnection {
                vpn.refreshExtensionStatus()
                vpn.refreshDevices()
            }
        }
        .onChange(of: input, initial: true) { _, value in
            directory = ZDeviceDirectory(value, pinned: pins.forServer(value.server))
        }
        .task(id: copyRevision) {
            guard !copiedIP.isEmpty else { return }
            do { try await Task.sleep(for: .milliseconds(1600)) } catch { return }
            if !Task.isCancelled { copiedIP = "" }
        }
        .onChange(of: server) { resetList() }
        .onChange(of: vpn.running) { _, running in if !running { resetList() } }
    }

    private func resetList() {
        query = ""
        copiedIP = ""
        filter = .all
    }

    private var connectionTitle: String {
        if vpn.retryingConnection { return "Проверка связи…" }
        if vpn.providerUnavailable { return "Статус неизвестен" }
        if vpn.registrationURL != nil { return "Нужен вход" }
        if vpn.running {
            if vpn.recoveryStatus == "Ожидаю сеть" { return "Ожидание сети" }
            if vpn.reconnecting { return "Восстанавливаю связь…" }
            return vpn.tunnelReady ? "Подключено" : "Проверяю подключение…"
        }
        if vpn.active || vpn.busy { return vpn.active ? vpn.state : "Подключение…" }
        return server.isEmpty ? "Подключить VPN" : "Отключено"
    }

    private var switchBinding: Binding<Bool> {
        Binding(get: { vpn.active || vpn.busy }, set: { enabled in
            if enabled { connect() } else { vpn.disconnect() }
        })
    }

    private var subtitle: String {
        if vpn.providerUnavailable || vpn.retryingConnection { return H2TServerAddress.displayName(server) }
        if vpn.tunnelReady {
            let name = vpn.hostname.isEmpty ? deviceName : vpn.hostname
            return [name, vpn.connectedIP].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return server.isEmpty ? "Выберите сервер Headscale" : H2TServerAddress.displayName(server)
    }

    private var connection: some View {
        Section {
            Toggle(isOn: switchBinding) {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        ZAppMark(size: 48)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(connectionTitle).font(.title3.weight(.semibold))
                        Text(subtitle)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .privacySensitive()
                    }
                }
                .padding(.vertical, 8)
            }
            .accessibilityLabel("VPN Headscale")
            .accessibilityValue(connectionTitle + ", " + subtitle)
            .disabled(vpn.busy || vpn.savingAutoConnect || vpn.retryingConnection)
            .contextMenu {
                if vpn.tunnelReady {
                    Button { h2tCopy(vpn.connectedIP) } label: {
                        Label("Скопировать мой IP", systemImage: "doc.on.doc")
                    }
                }
            }
            .listRowBackground(
                LinearGradient(colors: [H2TStyle.accent.opacity(0.09), .clear],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(Color(uiColor: .secondarySystemGroupedBackground))
            )
            if vpn.tunnelReady && !vpn.retryingConnection && vpn.registrationURL == nil {
                NavigationLink { ZConnectionDetails(vpn: vpn) } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            traffic(down: true).fixedSize()
                            Spacer(minLength: 4)
                            traffic(down: false).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            traffic(down: true)
                            traffic(down: false)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .accessibilityHint("Открыть статистику и проверку соединения")
            }
            if !vpn.providerUnavailable && !vpn.retryingConnection, let url = vpn.registrationURL {
                Link(destination: url) {
                    Label("Открыть регистрацию", systemImage: "arrow.up.right.square")
                        .font(.headline)
                }
            } else if !vpn.active && !vpn.busy && server.isEmpty {
                Button("Выбрать сервер Headscale", action: chooseServer)
            } else if vpn.running && !vpn.providerUnavailable && !vpn.retryingConnection && (vpn.profileExitUnavailable || vpn.recoveryExitUnavailable) {
                NavigationLink { ZExitNodeView(vpn: vpn) } label: {
                    Label("Узел выхода недоступен", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
        } footer: {
            if !vpn.providerUnavailable && !vpn.retryingConnection {
                if vpn.registrationURL != nil {
                    Text("Подтвердите устройство в Headscale и вернитесь в приложение. Оставьте VPN включённым.")
                } else if !vpn.running && !vpn.details.isEmpty && vpn.details != "VPN отключён." {
                    Text(vpn.details).textSelection(.enabled)
                } else if vpn.running && !vpn.profileError.isEmpty && vpn.profileError != vpn.managementError {
                    Text(vpn.profileError).foregroundStyle(.orange)
                }
            }
        }
    }

    private func traffic(down: Bool) -> some View {
        let bytes = down ? vpn.downloadBytesPerSecond : vpn.uploadBytesPerSecond
        return ZRateLabel(download: down, text: vpn.formattedBytes(bytes) + "/с")
    }

    @ViewBuilder private var shortcuts: some View {
        Section {
            if vpn.running || !server.isEmpty || vpn.profileDocument?.override != nil {
                NavigationLink { ZExitNodeView(vpn: vpn) } label: {
                    ZShortcutLabel("Exit Node", "globe", value: vpn.exitSummary)
                }
            }
            NavigationLink { H2TWiFiGatewayView(vpn: vpn) } label: {
                ZShortcutLabel("Локальные сети", "network", value: vpn.sharingSummary, color: H2TStyle.indigo)
            }
            NavigationLink {
                H2TSelectedRoutesView(vpn: vpn, server: vpn.routeSettingsServer)
                    .id(vpn.routeSettingsServer)
            } label: {
                ZShortcutLabel("Маршруты", "arrow.up.arrow.down", value: vpn.routePreferenceSummary)
            }
        }
        Section {
            NavigationLink { ZRouterDirectory(vpn: vpn) } label: {
                ZShortcutLabel("TailscaleKeen", "wifi.router", value: "Панели и USB")
            }
            NavigationLink { ZCloudPhotosView() } label: {
                ZShortcutLabel(zPhotoText("Фото в облаке", "Cloud photos"), "icloud.and.arrow.up", value: "WebDAV")
            }
            NavigationLink { ZTaildropView(vpn: vpn, inboxOnly: true) } label: {
                ZShortcutLabel("Входящие файлы", "folder.fill")
            }
            NavigationLink { ZTaildropView(vpn: vpn) } label: {
                ZShortcutLabel("Отправить файл", "paperplane.fill", color: H2TStyle.indigo)
            }
        }
    }

    @ViewBuilder private var deviceList: some View {
        if !vpn.managementError.isEmpty {
            ZProviderNotice(vpn: vpn)
        } else {
            if filter != .all {
                Section {
                    Button { filter = .all } label: {
                        Label(filter.rawValue, systemImage: "xmark.circle.fill")
                    }
                    .accessibilityLabel("Сбросить фильтр «\(filter.rawValue)»")
                }
            }
            if directory.count == 0 {
                Section {
                    if !searchTerm.isEmpty {
                        Text("Совпадений нет.").foregroundStyle(.secondary)
                        Button("Очистить поиск") { query = "" }
                    } else if !vpn.hasLoadedDevices {
                        ProgressView("Загружаю устройства…")
                    } else if filter == .favorites {
                        Text("Смахните устройство вправо, чтобы закрепить его.").foregroundStyle(.secondary)
                    } else if filter != .all {
                        Text("Подходящих устройств нет.").foregroundStyle(.secondary)
                    } else {
                        Text("В этой сети пока только это устройство.").foregroundStyle(.secondary)
                    }
                }
            }
            if !directory.favorites.isEmpty {
                Section("Закреплённые") { rows(directory.favorites, pinned: true) }
            }
            if !directory.others.isEmpty {
                Section {
                    rows(directory.others, pinned: false)
                } header: {
                    let title = directory.favorites.isEmpty ? "Устройства" : "Другие устройства"
                    let count = searchTerm.isEmpty && filter == .all
                        ? "В сети \(directory.online) из \(directory.total)"
                        : "Найдено \(directory.count) из \(directory.total)"
                    ViewThatFits(in: .horizontal) {
                        HStack { Text(title); Spacer(); Text(count).textCase(nil) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading) { Text(title); Text(count).textCase(nil) }
                    }
                }
            }
        }
    }

    private func rows(_ items: [ZDeviceDirectory.Row], pinned: Bool) -> some View {
        ForEach(items) { row in
            let peer = row.peer
            NavigationLink {
                H2TPeerDetailView(vpn: vpn, device: peer)
            } label: {
                HStack(spacing: 12) {
                    if !typeSize.isAccessibilitySize {
                        ZPeerBadge(device: peer)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(row.name).font(.body.weight(.medium))
                            if peer.exitNode {
                                Image(systemName: "globe").foregroundStyle(H2TStyle.accent)
                                    .accessibilityLabel("Текущий Exit Node")
                            }
                        }
                        if typeSize.isAccessibilitySize {
                            Text(peer.online ? "В сети" : "Не в сети")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if copiedIP == peer.id {
                            Label("IP скопирован", systemImage: "checkmark")
                                .font(.subheadline).foregroundStyle(H2TStyle.accent)
                        } else {
                            Text(peer.address)
                                .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                .privacySensitive()
                            if let result = vpn.pingResults[peer.id] {
                                Text(result).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .swipeActions(edge: .leading) {
                pinButton(peer, pinned: pinned).tint(.orange)
            }
            .swipeActions(edge: .trailing) {
                Button { copyIP(peer) } label: { Label("Копировать IP", systemImage: "doc.on.doc") }
                    .tint(H2TStyle.accent).disabled(peer.ips.isEmpty)
            }
            .contextMenu {
                pinButton(peer, pinned: pinned)
                Button { copyIP(peer) } label: { Label("Скопировать IP", systemImage: "doc.on.doc") }
                    .disabled(peer.ips.isEmpty)
                if !peer.dnsName.isEmpty {
                    Button { h2tCopy(peer.dnsName) } label: { Label("Скопировать имя", systemImage: "textformat") }
                }
                Button { vpn.ping(peer) } label: { Label("Проверить отклик", systemImage: "waveform.path") }
                    .disabled(!peer.online || peer.pingAddress == nil || vpn.pingBusy.contains(peer.id))
            }
        }
    }

    private func pinButton(_ peer: H2TDevice, pinned: Bool) -> some View {
        Button { pins.toggle(peer.id, server: vpn.bookmarkScope) } label: {
            Label(pinned ? "Открепить" : "Закрепить", systemImage: pinned ? "pin.slash" : "pin")
        }
        .disabled(vpn.bookmarkScope.isEmpty)
    }

    private func copyIP(_ peer: H2TDevice) {
        guard let address = peer.ips.first else { return }
        h2tCopy(address)
        copiedIP = peer.id
        copyRevision &+= 1
    }
}


@MainActor
struct ZExitNodeView: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject private var admin: H2TAdminStore
    @State private var saveError = ""
    @ObservedObject private var liveActivity = ZHSActivityController.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var request: ZHSWidgetRoute?

    init(vpn: H2TVPNController, requestedAction: ZHSWidgetRoute = .exit) {
        self.vpn = vpn
        _request = State(initialValue: requestedAction == .exit ? nil : requestedAction)
    }

    private var canResume: Bool { vpn.exitPaused && !vpn.offersExit && canOffer }

    private func perform(_ action: ZHSWidgetRoute) {
        guard !locked else { return }
        switch action {
        case .start:
            guard canOffer, !vpn.exitRequested, !vpn.offersExit, !vpn.exitPaused else { return }
            saveError = vpn.setSharingExit(true)
        case .pause:
            guard vpn.canPauseExit else { return }
            saveError = vpn.pauseSharingExit()
        case .resume:
            guard canResume else { return }
            saveError = vpn.setSharingExit(true)
        case .stop:
            guard vpn.exitRequested || vpn.offersExit || vpn.exitPaused else { return }
            saveError = vpn.setSharingExit(false)
        default: return
        }
        if saveError.isEmpty { request = nil }
    }

    // A widget link can also be opened externally. Require an explicit choice
    // with the current device state before changing any route.
    @ViewBuilder private var confirmation: some View {
        if let action = request {
            Section {
                switch action {
                case .start:
                    Text("Разрешить другим устройствам выходить в интернет через этот телефон? Может расходоваться мобильный трафик.")
                    Button("Начать раздачу") { perform(.start) }
                        .disabled(locked || !canOffer || vpn.exitRequested || vpn.offersExit || vpn.exitPaused)
                case .pause:
                    Text("Интернет через это устройство временно станет недоступен. VPN останется подключённым.")
                    Button("Поставить на паузу") { perform(.pause) }.disabled(locked || !vpn.canPauseExit)
                case .resume:
                    Text("Другие устройства снова смогут выходить в интернет через этот телефон после одобрения маршрута в Headscale. Может расходоваться мобильный трафик.")
                    Button("Продолжить раздачу") { perform(.resume) }.disabled(locked || !canResume)
                case .stop:
                    Text("Завершить раздачу интернета и эфир активности? Настройки локальных сетей сохранятся.")
                    Button("Остановить раздачу", role: .destructive) { perform(.stop) }
                        .disabled(locked || !(vpn.exitRequested || vpn.offersExit || vpn.exitPaused))
                default: EmptyView()
                }
                Button("Отмена", role: .cancel) { request = nil }
            } header: { Text("Подтверждение действия") }
        }
    }
    private var selected: H2TProfileRoute { vpn.chosenRoute }
    private var usingRemote: Bool {
        selected.exitID != nil || (vpn.running && !vpn.exitNodeID.isEmpty)
    }
    private var locked: Bool {
        vpn.busy || vpn.retryingConnection || vpn.providerUnavailable ||
            (vpn.active && !vpn.running) || (vpn.running && vpn.gatewayPhase == .applying)
    }
    private var canOffer: Bool {
        vpn.tunnelReady && !usingRemote && !vpn.routeSettling &&
            vpn.profileDocument != nil && vpn.managementError.isEmpty
    }
    private var options: [H2TDevice] {
        vpn.devices.filter { $0.exitNodeOption && !$0.selfDevice }.sorted {
            if $0.online != $1.online { return $0.online }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }

    private func choose(_ id: String?) {
        guard !locked, !vpn.exitRequested, !vpn.offersExit else { return }
        saveError = ""
        var route = selected
        route.exitID = id
        route.legacyFallback = false
        vpn.overrideRoute(route, temporarily: false)
    }

    var body: some View {
        List {
            if vpn.providerUnavailable || vpn.retryingConnection {
                ZProviderNotice(vpn: vpn)
            } else {
                confirmation
                ownExit
                if !vpn.exitRequested && !vpn.offersExit && !vpn.exitPaused {
                    remoteExit
                    if selected.exitID != nil { allowLAN }
                    if vpn.profileDocument?.override != nil {
                        Section {
                            Button("Вернуть выбор по профилям") { vpn.resumeNetworkProfiles() }
                                .disabled(locked)
                        } footer: {
                            Text("Ручной выбор действует до возврата к профилям сети.")
                        }
                    }
                }
                if !saveError.isEmpty || (!vpn.profileError.isEmpty && vpn.profileError != vpn.managementError) {
                    Section { Text(saveError.isEmpty ? vpn.profileError : saveError).foregroundStyle(.red) }
                } else if !vpn.profileStatus.isEmpty && vpn.running && !vpn.exitRequested {
                    Section { Text(vpn.profileStatus).foregroundStyle(.orange) }
                }
            }
        }
        .navigationTitle("Exit Node")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { refresh() }
        .refreshable {
            if vpn.providerUnavailable { vpn.retryConnection() }
            else { refresh() }
        }
    }

    private func refresh() {
        guard vpn.running, !vpn.providerUnavailable, !vpn.retryingConnection else { return }
        vpn.refreshExtensionStatus()
        vpn.refreshDevices()
    }

    private var ownExit: some View {
        Section {
            if vpn.exitPaused {
                Label("На паузе", systemImage: "pause.circle.fill").foregroundStyle(.orange)
            } else if vpn.offersExit {
                Label("Раздача включена", systemImage: "antenna.radiowaves.left.and.right")
                    .foregroundStyle(H2TStyle.accent)
            } else if vpn.exitRequested {
                Label(vpn.running ? "Проверяю подключение…" : "Ожидаю VPN", systemImage: "clock")
            }
            if vpn.tunnelReady, vpn.offersExit || vpn.exitPaused,
               let start = vpn.exitPhaseStart, start <= Date() {
                LabeledContent(vpn.exitPaused ? "Время на паузе" : "Время раздачи") {
                    Text(start, style: .timer).monospacedDigit()
                }
                if !vpn.advertisedSubnet.isEmpty {
                    LabeledContent("Локальные маршруты", value: String(vpn.advertisedSubnet.split(separator: ",").count))
                }
            }
            if request == nil {
                if vpn.exitPaused || vpn.exitRequested || vpn.offersExit {
                    let controls = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                    controls {
                        if vpn.exitPaused {
                            Button { perform(.resume) } label: {
                                Label("Продолжить", systemImage: "play.fill").frame(maxWidth: .infinity)
                            }.disabled(locked || !canResume)
                        } else if vpn.canPauseExit {
                            Button { perform(.pause) } label: {
                                Label("Пауза", systemImage: "pause.fill").frame(maxWidth: .infinity)
                            }.disabled(locked)
                        }
                        Button(role: .destructive) { request = .stop } label: {
                            Label("Стоп", systemImage: "stop.fill").frame(maxWidth: .infinity)
                        }.disabled(locked)
                    }.buttonStyle(.bordered).controlSize(.large)
                } else {
                    Button { perform(.start) } label: {
                        Label("Начать раздачу", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).controlSize(.large).disabled(locked || !canOffer)
                }
            }
            if vpn.offersExit || vpn.exitPaused {
                if let notice = liveActivity.notice {
                    Label(notice, systemImage: "info.circle").font(.footnote).foregroundStyle(.secondary)
                }
                if liveActivity.visible {
                    Label("Эфир активности запущен", systemImage: "waveform").font(.footnote).foregroundStyle(.secondary)
                } else {
                    Button("Запустить эфир активности") { refresh(); liveActivity.retry() }
                        .disabled(!vpn.running)
                }
                NavigationLink { ZWidgetSettings(vpn: vpn) } label: {
                    ZShortcutLabel("Виджет и эфир", "rectangle.stack", color: H2TStyle.indigo)
                }
            }
            if vpn.exitRequested && vpn.running && !vpn.wifiGatewayStatus.isEmpty {
                Text(vpn.wifiGatewayStatus).font(.subheadline).foregroundStyle(.secondary)
            }
        } header: {
            Text("\(vpn.thisDevice) как Exit Node")
        } footer: {
            if vpn.exitPaused {
                Text(vpn.running ? "Время на паузе отображается в эфире. «Продолжить» возобновит раздачу. «Стоп» завершит эфир. VPN и локальные сети сохранятся." : "Подключите VPN, чтобы продолжить раздачу.")
            } else if vpn.exitRequested {
                if vpn.wifiGatewaySettings?["independentExit"] as? Bool != true {
                    Text("Раздача привязана к выбранной сети. Чтобы управлять паузой, нажмите «Стоп», затем «Начать раздачу».")
                } else {
                    Text("«Пауза» временно отключает выход в интернет через это устройство. «Стоп» завершает раздачу и эфир. VPN и доступ к локальным сетям сохраняются.")
                }
            } else if !vpn.running {
                Text("Для раздачи интернета подключитесь к Headscale.")
            } else if usingRemote {
                Text("Сначала выберите «Напрямую» в списке узлов выхода.")
            } else {
                Text("После одобрения в Headscale другие устройства смогут выходить в интернет через этот телефон. Возможен расход мобильного трафика.")
            }
        }
    }

    @ViewBuilder private var remoteExit: some View {
        let choices = options
        if !vpn.managementError.isEmpty && vpn.running {
            ZProviderNotice(vpn: vpn)
        }
        Section {
            Button { choose(nil) } label: {
                HStack {
                    ZShortcutLabel("Напрямую", "globe")
                    Spacer()
                    if selected.exitID == nil { check }
                }
            }.foregroundStyle(.primary)
            ForEach(choices) { item in
                Button { choose(item.id) } label: {
                    HStack(spacing: 12) {
                        ZPeerBadge(device: item)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(admin.node(for: item.ips)?.title ?? item.title)
                            Text(item.online ? item.address : "Не в сети")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if selected.exitID == item.id { check }
                    }.padding(.vertical, 4)
                }
                .foregroundStyle(.primary)
                .disabled(!item.online || !vpn.tunnelReady)
            }
            if let id = selected.exitID, id.isEmpty || !choices.contains(where: { $0.id == id }) {
                HStack {
                    Text(id.isEmpty ? "Первый доступный узел" : "Сохранённый узел")
                    Spacer()
                    check
                }
            }
        } header: {
            Text("Выход в интернет")
        } footer: {
            if !vpn.running {
                Text("Для загрузки узлов подключитесь к Headscale. Здесь можно вернуть прямой выход в интернет.")
            } else if choices.isEmpty && vpn.managementError.isEmpty {
                Text("В сети пока нет доступных узлов выхода.")
            } else if !choices.isEmpty {
                Text("Через выбранный узел идёт IPv4-трафик. IPv6 остаётся на обычном подключении.")
            }
        }
        .disabled(locked || vpn.profileDocument == nil)

        if vpn.running && vpn.managementError.isEmpty {
            Section { H2TLabelRow("Сейчас", value: vpn.exitSummary) }
        }
    }

    private var allowLAN: some View {
        Section {
            Toggle("Доступ к локальной сети", isOn: Binding(get: { selected.allowLAN }, set: { on in
                var route = selected
                route.allowLAN = on
                vpn.overrideRoute(route, temporarily: false)
            }))
            .disabled(locked || vpn.profileDocument == nil)
        } footer: {
            Text("Сохраняет прямой доступ к устройствам в Wi-Fi или Ethernet, например к принтеру.")
        }
    }

    private var check: some View {
        Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(H2TStyle.accent)
            .accessibilityLabel("Выбрано")
    }
}

@MainActor
private struct ZSettingsView: View {
    @ObservedObject var vpn: H2TVPNController
    let server: String
    @Binding var deviceName: String
    let chooseServer: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rename = false
    @State private var draft = ""
    @State private var renameError = ""
    private var name: String { vpn.hostname.isEmpty ? deviceName : vpn.hostname }

    var body: some View {
        List {
            Section(vpn.thisDevice) {
                Button {
                    draft = name
                    rename = true
                } label: {
                    LabeledContent("Имя", value: name)
                }.disabled(!vpn.running || vpn.managementBusy)
                if !renameError.isEmpty { Text(renameError).foregroundStyle(.red) }
                if vpn.running && !vpn.connectedIP.isEmpty {
                    Button { h2tCopy(vpn.connectedIP) } label: {
                        LabeledContent("Мой IP") {
                            Text(vpn.connectedIP).monospacedDigit()
                            Image(systemName: "doc.on.doc").font(.caption)
                        }
                    }.accessibilityHint("Скопировать адрес")
                }
                Button(action: chooseServer) {
                    LabeledContent("Сервер", value: server.isEmpty ? "Выбрать" : H2TServerAddress.displayName(server))
                }.disabled(vpn.busy)
            }
            Section {
                NavigationLink { ZDNSView(vpn: vpn) } label: { ZShortcutLabel("DNS", "network") }
                NavigationLink { H2TNetworkProfilesView(vpn: vpn) } label: {
                    ZShortcutLabel("Профили сети", "wifi", color: H2TStyle.indigo)
                }
                NavigationLink { ZConnectionDetails(vpn: vpn) } label: {
                    ZShortcutLabel("Статистика и проверка", "waveform.path.ecg")
                }
                NavigationLink { ZWidgetSettings(vpn: vpn) } label: {
                    ZShortcutLabel("Виджет и эфир", "rectangle.stack", color: H2TStyle.indigo)
                }
                NavigationLink { ZAdvancedView(vpn: vpn) } label: {
                    ZShortcutLabel("Дополнительно", "ellipsis.circle")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("ZHeadscale " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
                    Text("Ядро Tailscale 1.106.6 · WireGuard")

                }
            }
        }
        .navigationTitle("Настройки")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: vpn.registrationURL) { _, url in if url != nil { dismiss() } }
        .alert("Имя в сети Headscale", isPresented: $rename) {
            TextField("Имя устройства", text: $draft).h2tInput()
            Button("Отмена", role: .cancel) {}
            Button("Сохранить") {
                let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                vpn.rename(to: value) { ok in
                    if ok { deviceName = value; renameError = "" }
                    else { renameError = vpn.managementError.isEmpty ? "Не удалось изменить имя." : vpn.managementError }
                }
            }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }
}

@MainActor
private struct ZDNSView: View {
    @ObservedObject var vpn: H2TVPNController
    var body: some View {
        List {
            Section {
                Toggle("Использовать DNS Headscale", isOn: Binding(get: {
                    !vpn.exitNodeID.isEmpty || !vpn.chosenRoute.networkDNS
                }, set: { enabled in
                    vpn.changeCurrentDNS(useNetwork: !enabled)
                }))
                .disabled(!vpn.running || !vpn.exitNodeID.isEmpty || vpn.profileDocument == nil ||
                          vpn.profileNetwork.isEmpty || vpn.routeSettling || vpn.chosenRoute.exitID != nil)
            } footer: {
                if !vpn.running { Text("Подключитесь к Headscale, чтобы изменить DNS.") }
                else if !vpn.exitNodeID.isEmpty || vpn.chosenRoute.exitID != nil {
                    Text("При использовании Exit Node DNS настраивается туннелем.")
                } else {
                    Text("Настройка действует для текущего профиля сети. DNS Headscale позволяет обращаться к устройствам по имени.")
                }
            }
            if !vpn.profileError.isEmpty { Text(vpn.profileError).foregroundStyle(.red) }
            if vpn.running {
                Section("От сервера Headscale") {
                    H2TLabelRow("DNS-серверы", value: vpn.dnsServers.isEmpty ? "Не заданы" : vpn.dnsServers.joined(separator: ", "))
                    H2TLabelRow("Домены поиска", value: vpn.dnsDomains.isEmpty ? "Нет" : vpn.dnsDomains.joined(separator: ", "))
                }.textSelection(.enabled)
            }
        }
        .navigationTitle("DNS")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct ZConnectionDetails: View {
    @ObservedObject var vpn: H2TVPNController
    var body: some View {
        List {
            Section {
                NavigationLink("Проверить соединение") { H2TConnectivityView(vpn: vpn) }
                H2TLabelRow("Состояние", value: vpn.state)
                H2TLabelRow("Публичный IPv4", value: vpn.publicIP.isEmpty ? (vpn.publicIPBusy ? "Проверяю…" : "—") : vpn.publicIP)
                if let checked = vpn.publicIPCheckedAt, !vpn.publicIP.isEmpty {
                    LabeledContent("Последняя проверка IP") { Text(checked, style: .relative) }
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                if !vpn.publicIPError.isEmpty { Text(vpn.publicIPError).font(.footnote).foregroundStyle(.secondary) }
                if !vpn.managementError.isEmpty { Text(vpn.managementError).foregroundStyle(.orange) }
            }
            if vpn.running {
                Section("За этот сеанс") {
                    H2TLabelRow("Получено", value: vpn.formattedBytes(vpn.rxBytes))
                    H2TLabelRow("Отправлено", value: vpn.formattedBytes(vpn.txBytes))
                    H2TLabelRow("Скорость приёма", value: vpn.formattedBytes(vpn.downloadBytesPerSecond) + "/с")
                    H2TLabelRow("Скорость отправки", value: vpn.formattedBytes(vpn.uploadBytesPerSecond) + "/с")
                }
                H2TTrafficChart(samples: vpn.rateHistory).listRowInsets(EdgeInsets())
            }
        }
        .refreshable {
            vpn.refreshExtensionStatus()
            vpn.refreshPublicIP(force: true)
        }
        .navigationTitle("Соединение Headscale")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { vpn.refreshPublicIP(force: true) }
    }
}

@MainActor
private struct ZWidgetSettings: View {
    @ObservedObject var vpn: H2TVPNController
    @ObservedObject private var live = ZHSActivityController.shared
    @State private var commandCount: Int?
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    private var exitLabel: String {
        if vpn.exitPaused { return "На паузе" }
        if vpn.offersExit { return "Включена" }
        return vpn.exitRequested ? "Ожидает сети" : "Выключена"
    }
    private func inspect() {
        commandCount = ZHSControlCatalog.packagedCount()
        live.inspect(refresh: true)
        vpn.refreshExtensionStatus()
    }

    var body: some View {
        List {
            Section {
                LabeledContent("Расширение виджета", value: live.installed ? "Найдено" : "Не найдено")
                if let configured = live.configured {
                    LabeledContent("Виджет на экране", value: configured ? "Добавлен" : "Не добавлен")
                }
                LabeledContent("Общая группа", value: ZHSWidgetStore.container == nil ? "Недоступна" : "Доступна")
                if let commandCount {
                    LabeledContent("Команды в пакетах", value: "\(commandCount) из \(ZHSControlCatalog.expectedCount)")
                    if commandCount < ZHSControlCatalog.expectedCount {
                        Text("Проверьте подпись. В приложении и виджете должны сохраниться папки Metadata.appintents.")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                }
                Button("Проверить ещё раз") { inspect() }
            } header: {
                Text("Виджет ZHeadscale")
            } footer: {
                if !live.installed && live.configured != true {
                    Text("Не удалось найти ZHeadscaleWidgets.appex в приложении. При подписи сохраните оба расширения, включая виджет. Переустановите поверх этой версии.")
                } else {
                    Text("Добавьте средний виджет ZHeadscale на экран «Домой». Кнопки управляют VPN и раздачей без перехода в приложение. Для показа статуса и таймера нужна общая группа App Groups.")
                }
            }
            Section {
                LabeledContent("Раздача интернета", value: exitLabel)
                LabeledContent("Разрешение iOS", value: live.permitted ? "Есть" : "Нет")
                LabeledContent("Эфир", value: live.visible ? "Активен" : "Не активен")
                if let note = live.notice { Text(note).font(.footnote).foregroundStyle(.orange).textSelection(.enabled) }
                if vpn.offersExit || vpn.exitPaused {
                    Button(live.visible ? "Обновить эфир" : "Запустить эфир") {
                        inspect()
                        live.retry()
                    }.disabled(!vpn.running)
                }
                Button("Открыть настройки iOS") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } header: {
                Text("Эфир активности")
            } footer: {
                Text("Запустите раздачу через виджет или в разделе Exit Node. Управляйте ей на экране блокировки или в развёрнутом Dynamic Island. «Стоп» завершает раздачу, оставляя VPN включённым.")
            }
        }
        .navigationTitle("Виджет и эфир")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { inspect() }
        .onChange(of: phase) { _, next in if next == .active { inspect() } }
    }
}

@MainActor
private struct ZAdvancedView: View {
    @ObservedObject var vpn: H2TVPNController
    @EnvironmentObject private var admin: H2TAdminStore
    var body: some View {
        List {
            Section {
                Toggle("Автоподключение", isOn: Binding(
                    get: { vpn.autoConnectPreferred },
                    set: { vpn.setAutoConnect($0) }
                )).disabled(vpn.busy || vpn.savingAutoConnect)
            } footer: {
                Text("После включения Headscale iPhone сможет восстанавливать соединение. Ручное отключение ставит автоподключение на паузу.")
            }
            Section("Headscale") {
                if admin.enabled {
                    NavigationLink("Управление сервером") { H2TAdminOverviewView() }
                    NavigationLink("Все устройства сервера") { H2TManagedDevicesView(vpn: vpn) }
                }
                NavigationLink("Доступ администратора") { H2TAdminAccessView() }
            }
            Section {
                Button("Обновить устройства") { vpn.refreshDevices() }.disabled(!vpn.running)
                Button("Перечитать профиль VPN") { vpn.reloadProfile() }.disabled(vpn.busy)
                Toggle("Совместимость с локальным JIT", isOn: Binding(
                    get: { vpn.localJITEnabled }, set: { vpn.setLocalJITEnabled($0) }
                ))
                if vpn.active && vpn.localJITEnabled != vpn.localJITActive {
                    Text("Переподключите VPN для применения настройки.").font(.footnote).foregroundStyle(.secondary)
                }
                if !vpn.managementError.isEmpty { Text(vpn.managementError).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Дополнительно")
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
