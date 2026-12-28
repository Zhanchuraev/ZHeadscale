import ActivityKit
import AppIntents
import Foundation
import SwiftUI
import WidgetKit

private enum Palette {
    // Light ink on the navy activity and the system's black Dynamic Island.
    static let ice = Color(red: 0.54, green: 0.78, blue: 1)
    static let background = Color(red: 0.035, green: 0.075, blue: 0.16)
    static let cobalt = Color(red: 0.08, green: 0.30, blue: 0.78)
    static let stop = Color(red: 1, green: 0.59, blue: 0.61)
}

// A future entry removes the last reported status even if WidgetKit defers
// the next provider run. Missing App Group access is not evidence of a disconnect.
private struct VPNEntry: TimelineEntry {
    static let lifetime = ZHSWidgetSnapshot.lifetime
    let date: Date
    let status: ZHSWidgetSnapshot?
    let outdated: Bool

    init(at date: Date, snapshot: ZHSWidgetSnapshot? = nil) {
        self.date = date
        let valid = snapshot?.valid(at: date) == true
        status = valid ? snapshot : nil
        outdated = snapshot != nil && !valid
    }

    // Gallery preview only. A live timeline never fabricates a connection.
    static func preview() -> Self {
        let now = Date()
        return VPNEntry(at: now, snapshot: .make(connected: true, phase: "exit", exitID: "",
            subnets: "preview", since: now.addingTimeInterval(-372), independent: true, now: now))
    }

    var symbol: String {
        guard let status else { return "shield" }
        if status.warning == true { return "exclamationmark.triangle.fill" }
        if !status.connected { return "shield.slash" }
        if status.pausedAt != nil { return "pause.circle.fill" }
        return status.servingExit ? "antenna.radiowaves.left.and.right" : "checkmark.shield.fill"
    }

    var title: String {
        guard let status else { return outdated ? "Статус устарел" : "Управление VPN" }
        if status.warning == true { return "Сбой соединения" }
        if status.pausedAt != nil { return "Раздача на паузе" }
        if status.servingExit { return "Раздача включена" }
        return status.connected ? "VPN подключён" : "VPN отключён"
    }

    var shortTitle: String {
        guard let status else { return outdated ? "Нет данных" : "Управление" }
        if status.warning == true { return "Сбой сети" }
        if status.pausedAt != nil { return "Пауза раздачи" }
        if status.servingExit { return "Раздача" }
        return status.connected ? "VPN включён" : "VPN выключен"
    }

    var detail: String { status?.detail ?? "" }

    var start: Date? { status?.timerStart }
    var timeHint: String {
        if status?.pausedAt != nil { return "Время на паузе" }
        return status?.servingExit == true ? "Время раздачи интернета" : "Время подключения VPN"
    }
}

private struct VPNProvider: TimelineProvider {
    func placeholder(in context: Context) -> VPNEntry {
        VPNEntry.preview()
    }

    func getSnapshot(in context: Context, completion: @escaping (VPNEntry) -> Void) {
        if context.isPreview { completion(.preview()); return }
        let state = ZHSWidgetStore.read()
        completion(VPNEntry(at: Date(), snapshot: state))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VPNEntry>) -> Void) {
        let snapshot = ZHSWidgetStore.read()
        let now = Date()
        let entry = VPNEntry(at: now, snapshot: snapshot)
        var entries = [entry]
        if let current = entry.status {
            entries.append(VPNEntry(at: current.expiresAt, snapshot: current))
        }
        let refreshAt = entry.status?.nextRefresh(after: now) ?? now.addingTimeInterval(VPNEntry.lifetime)
        completion(Timeline(entries: entries, policy: .after(refreshAt)))
    }
}

private struct Elapsed: View {
    let start: Date
    let style: Font.TextStyle
    let description: String

    var body: some View {
        Text(start, style: .timer)
            .font(.system(style, design: .rounded).weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .accessibilityHint(Text(description))
            .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct VPNWidgetView: View {
    let entry: VPNEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    private var isHome: Bool { family == .systemSmall || family == .systemMedium }
    private var accent: Color {
        guard mode == .fullColor else { return .primary }
        return colorScheme == .dark ? Palette.ice : Palette.cobalt
    }
    private var destructiveTint: Color {
        guard mode == .fullColor else { return .primary }
        return colorScheme == .dark ? Palette.stop : Color(red: 0.71, green: 0.10, blue: 0.17)
    }
    private var stateTint: Color {
        guard let status = entry.status, status.connected else { return .secondary }
        if status.pausedAt != nil && mode == .fullColor {
            return colorScheme == .dark ? .orange : Color(red: 0.59, green: 0.29, blue: 0.01)
        }
        return accent
    }

    var body: some View {
        content.containerBackground(for: .widget) {
            if isHome && mode == .fullColor {
                if colorScheme == .dark {
                    Palette.background
                } else {
                    Color(red: 0.96, green: 0.975, blue: 1)
                }
            } else {
                Color.clear
            }
        }
    }

    private var lockControl: (command: ZHSControlCommand, symbol: String, short: String, title: String) {
        guard let status = entry.status else {
            if entry.outdated { return (.refresh, "arrow.clockwise", "Статус", "Обновить статус") }
            return (.connect, "power", "Вкл.", "Включить VPN")
        }
        switch status.quickExitAction {
        case .resume: return (.resume, "play.fill", "Пуск", "Продолжить")
        case .pause: return (.pause, "pause.fill", "Пауза", "Пауза раздачи")
        case .stop: return (.stop, "stop.fill", "Стоп", "Стоп раздачи")
        default: break
        }
        return status.connected ? (.disconnect, "power", "Выкл.", "Отключить VPN")
                                : (.connect, "power", "Вкл.", "Включить VPN")
    }

    @ViewBuilder private var content: some View {
        switch family {
        case .accessoryCircular:
            let action = lockControl
            ZHSControlButton(action.command) {
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 2) {
                        Image(systemName: action.symbol).font(.headline).widgetAccentable()
                        if typeSize <= .large { Text(action.short).font(.caption2.bold()).lineLimit(1) }
                    }
                }.contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(action.title))
            .accessibilityValue(Text(entry.title))
        case .accessoryRectangular:
            let action = lockControl
            ZHSControlButton(action.command) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(entry.title, systemImage: entry.symbol)
                        .font(.caption.weight(.medium)).widgetAccentable()
                    Label(action.title, systemImage: action.symbol).font(.headline)
                    if typeSize <= .large, let start = entry.start {
                        Elapsed(start: start, style: .caption, description: entry.timeHint)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(action.title))
            .accessibilityValue(Text(entry.title))
        case .systemMedium:
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    summary
                    if let status = entry.status {
                        vpnPower(connected: status.connected)
                    } else if !entry.outdated {
                        vpnPower(connected: false)
                        vpnPower(connected: true)
                    }
                }
                VStack(spacing: 4) {
                    if let status = entry.status {
                        exitCommands(status)
                    } else if !entry.outdated {
                        Text("Exit Node").font(.caption.weight(.medium))
                        HStack(spacing: 4) {
                            exitButton(.start, "Старт", "Начать раздачу интернета")
                            exitButton(.stop, "Стоп", "Завершить раздачу интернета")
                        }
                        HStack(spacing: 4) {
                            exitButton(.pause, "Пауза", "Поставить раздачу на паузу")
                            exitButton(.resume, "Продолжить", "Продолжить раздачу интернета")
                        }
                    } else {
                        unavailableCommands
                    }
                    HStack(spacing: 3) {
                        if let url = URL(string: "zheadscale://files") {
                            Link(destination: url) { Image(systemName: "folder.fill").frame(maxWidth: .infinity, minHeight: 32) }
                                .accessibilityLabel("Открыть входящие файлы")
                        }
                        if let enabled = entry.status?.externalRoutes {
                            ZHSControlButton(enabled ? .routesPause : .routesResume) {
                                Image(systemName: enabled ? "arrow.triangle.branch" : "pause.circle")
                                    .foregroundStyle(enabled ? accent : Color.orange)
                                    .frame(maxWidth: .infinity, minHeight: 32)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(enabled ? "Приостановить внешние маршруты" : "Возобновить внешние маршруты")
                        }
                        if let enabled = entry.status?.listEnabled {
                            ZHSControlButton(enabled ? .listPause : .listResume) {
                                HStack(spacing: 1) {
                                    Image(systemName: "list.bullet")
                                    Image(systemName: enabled ? "pause.fill" : "play.fill").font(.caption2)
                                }
                                .foregroundStyle(enabled ? accent : Color.orange)
                                .frame(maxWidth: .infinity, minHeight: 32)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(enabled ? "Приостановить закреплённый список" : "Возобновить закреплённый список")
                            .accessibilityHint("Остальные списки сохранятся")
                        }
                        if let url = URL(string: "zheadscale://routers") {
                            Link(destination: url) { Image(systemName: "wifi.router.fill").frame(maxWidth: .infinity, minHeight: 32) }
                                .accessibilityLabel("Открыть панели роутеров")
                        }
                    }.foregroundStyle(accent)
                }
                .frame(maxWidth: .infinity)
            }
        default:
            VStack(alignment: .leading, spacing: 4) {
                summary
                if let status = entry.status {
                    if let quickAction = status.quickExitAction {
                        // Pause/resume and end sharing are separate from VPN power.
                        HStack(spacing: 4) {
                            if quickAction == .resume {
                                quick(.resume, "play.fill", "Продолжить раздачу интернета")
                            } else if quickAction == .pause {
                                quick(.pause, "pause.fill", "Приостановить раздачу интернета")
                            }
                            quick(.stop, "stop.fill", "Остановить раздачу интернета")
                            quick(.disconnect, "power", "Отключить VPN полностью")
                        }
                    } else {
                        vpnPower(connected: status.connected)
                    }
                } else {
                    unavailableCommands
                }
            }
        }
    }

    private func quick(_ command: ZHSControlCommand, _ icon: String, _ spoken: String) -> some View {
        let color = command == .stop ? destructiveTint : accent
        return ZHSControlButton(command) {
            Image(systemName: icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(color)
                .widgetAccentable()
                .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 44)
                .background(color.opacity(0.12), in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(spoken))
        .accessibilityHint(Text(command == .stop ? "VPN останется подключённым." : ""))
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if typeSize <= .large {
                HStack(spacing: 8) {
                    Image(systemName: entry.symbol)
                        .foregroundStyle(stateTint)
                        .widgetAccentable()
                        .accessibilityHidden(true)
                    Text("ZHeadscale").font(.caption.weight(.semibold))
                    Spacer(minLength: 0)
                }
            }
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                Text(entry.title).font(.subheadline.weight(.semibold))
                Text(entry.shortTitle).font(.caption.weight(.semibold))
            }
            .accessibilityLabel(Text(entry.title))
            .invalidatableContent()
            if let start = entry.start {
                Elapsed(start: start, style: .title3, description: entry.timeHint)
                    .foregroundStyle(stateTint)
            }
            if !entry.detail.isEmpty && (entry.start == nil || (family == .systemMedium && typeSize <= .large)) {
                Text(entry.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func actionLabel(_ title: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.subheadline.weight(.semibold))
                .frame(width: 16)
                .foregroundStyle(tint)
                .widgetAccentable()
                .accessibilityHidden(true)
            ViewThatFits(in: .horizontal) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(title).font(.caption.weight(.semibold))
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 44, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }

    private func action(_ command: ZHSControlCommand, _ title: String, icon: String,
                        spoken: String? = nil, destructive: Bool = false) -> some View {
        let tint: Color = destructive ? destructiveTint : accent
        return ZHSControlButton(command) {
            actionLabel(title, icon: icon, tint: tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(spoken ?? title))
    }

    private func exitButton(_ command: ZHSControlCommand, _ title: String, _ spoken: String) -> some View {
        let tint: Color = command == .stop ? destructiveTint : accent
        return ZHSControlButton(command) {
            ViewThatFits(in: .horizontal) {
                Text(title)
                Image(systemName: command == .pause ? "pause.fill" : command == .stop ? "stop.fill" : "play.fill")
            }
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 28, maxHeight: .infinity)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(Text(spoken))
    }

    @ViewBuilder private func vpnPower(connected: Bool) -> some View {
        if connected {
            action(.disconnect, "Отключить", icon: "power", spoken: "Отключить VPN", destructive: true)
        } else {
            action(.connect, "Включить", icon: "power", spoken: "Включить VPN")
        }
    }

    // Lack of a shared container is not a disconnected tunnel. Offer explicit
    // commands without guessing its state or inverting a cached switch.
    @ViewBuilder private var unavailableCommands: some View {
        if entry.outdated {
            action(.refresh, "Обновить", icon: "arrow.clockwise", spoken: "Обновить статус VPN")
        } else {
            vpnPower(connected: false)
            vpnPower(connected: true)
        }
    }

    @ViewBuilder private func exitCommands(_ status: ZHSWidgetSnapshot) -> some View {
        switch status.primaryAction {
        case .start:
            action(.start, "Раздать", icon: "antenna.radiowaves.left.and.right", spoken: "Начать раздачу интернета")
        case .resume:
            action(.resume, "Продолжить", icon: "play.fill", spoken: "Продолжить раздачу интернета")
        case .pause:
            action(.pause, "Пауза", icon: "pause.fill", spoken: "Приостановить раздачу интернета")
        default:
            if !status.hasExitActivity, let url = URL(string: "zheadscale://exit") {
                Link(destination: url) {
                    actionLabel("Exit Node", icon: "globe", tint: accent)
                }
                .accessibilityLabel("Открыть настройки Exit Node")
            }
        }
        if status.hasExitActivity {
            action(.stop, "Стоп", icon: "stop.fill", spoken: "Остановить раздачу интернета", destructive: true)
        }
    }
}

private struct ZHSVPNWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ZHSWidgetStore.kind, provider: VPNProvider()) { entry in
            VPNWidgetView(entry: entry)
                .widgetURL(URL(string: "zheadscale://exit"))
        }
        .configurationDisplayName("ZHeadscale")
        .description("Включайте VPN, управляйте раздачей интернета и открывайте входящие файлы.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

// Advertising a default route and receiving Headscale approval are distinct.
// The activity knows only that this device is offering its connection.
private struct ExitPresentation {
    let start: Date
    let stale: Bool
    let paused: Bool
    let canPause: Bool
    let detail: String
    let warning: Bool
    var destination: URL? { URL(string: warning ? "zheadscale://health" : "zheadscale://exit") }

    init(_ context: ActivityViewContext<ZHSExitAttributes>) {
        start = context.state.phaseStartedAt
        stale = context.isStale || context.state.phaseStartedAt > Date()
        paused = context.state.paused
        canPause = context.state.canPause
        // Pausing the default route must not imply that LAN routes stopped.
        let network = context.state.routeCount.map { "Маршрутов \($0)" } ?? (context.state.paused ? "VPN подключён" : "WireGuard")
        warning = context.state.warning == true
        detail = ZHSWidgetSnapshot.networkDetail(network, subnetCount: context.state.subnetCount)
    }

    var icon: String {
        stale ? "arrow.clockwise" : warning ? "exclamationmark.triangle.fill" : (paused ? "pause.fill" : "antenna.radiowaves.left.and.right")
    }
    var title: String {
        stale ? "Статус устарел" : warning ? (paused ? "Пауза · сбой сети" : "Проверьте соединение") : (paused ? "Раздача на паузе" : "Раздача интернета")
    }
    var caption: String {
        stale ? "Нет свежих данных о раздаче" : detail
    }
    var timeHint: String { paused ? "Время на паузе" : "Время раздачи интернета" }
    var tint: Color { stale ? .white : warning ? Palette.stop : (paused ? .orange : Palette.ice) }
}

private struct ExitControls: View {
    let info: ExitPresentation

    private func control(_ command: ZHSControlCommand, _ title: String, symbol: String,
                         spoken: String) -> some View {
        let isStop = command == .stop
        let color = isStop ? Palette.stop : Palette.ice
        return ZHSControlButton(command) {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: symbol)
                Text(title)
                Image(systemName: symbol)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isStop ? color : Palette.background)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(isStop ? color.opacity(0.15) : color, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(spoken))
        .accessibilityHint(Text(isStop ? "VPN останется подключённым." : ""))
    }

    var body: some View {
        HStack(spacing: 8) {
            if info.stale {
                control(.refresh, "Обновить статус", symbol: "arrow.clockwise", spoken: "Обновить статус раздачи интернета")
            } else if info.paused {
                control(.resume, "Продолжить", symbol: "play.fill", spoken: "Продолжить раздачу интернета")
            } else if info.canPause {
                control(.pause, "Пауза", symbol: "pause.fill", spoken: "Приостановить раздачу интернета")
            }
            if !info.stale {
                control(.stop, "Стоп", symbol: "stop.fill", spoken: "Остановить раздачу интернета")
            }
        }
    }
}

@available(iOS 16.1, *)
private struct ExitLockScreen: View {
    let info: ExitPresentation
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                if typeSize <= .large {
                    Image(systemName: info.icon)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(info.tint)
                        .frame(width: 44, height: 44)
                        .background(info.tint.opacity(0.12), in: Circle())
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("ZHeadscale").font(.caption.weight(.semibold))
                        if !info.stale {
                            Elapsed(start: info.start, style: .headline, description: info.timeHint)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .foregroundStyle(info.tint)
                    Text(info.title).font(.headline).invalidatableContent()
                    Text(info.caption).font(.caption).foregroundStyle(Color.white.opacity(0.8))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            ExitControls(info: info)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .activityBackgroundTint(Palette.background)
        .activitySystemActionForegroundColor(Palette.ice)
    }
}

@available(iOS 16.1, *)
private struct ZHSExitActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZHSExitAttributes.self) { context in
            ExitLockScreen(info: ExitPresentation(context))
                .widgetURL(ExitPresentation(context).destination)
        } dynamicIsland: { context in
            let info = ExitPresentation(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("ZHeadscale", systemImage: info.icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(info.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if !info.stale {
                        Elapsed(start: info.start, style: .headline, description: info.timeHint)
                            .frame(width: 88)
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(info.tint)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(info.title).font(.headline).lineLimit(1).invalidatableContent()
                        Text(info.caption).font(.caption).lineLimit(1).foregroundStyle(Color.white.opacity(0.8))
                        ExitControls(info: info).padding(.top, 8)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: info.icon).foregroundStyle(info.tint).accessibilityLabel(Text(info.title))
            } compactTrailing: {
                if info.stale {
                    Text("VPN").font(.caption.weight(.semibold)).accessibilityLabel("Статус VPN устарел")
                } else {
                    Elapsed(start: info.start, style: .caption, description: info.timeHint)
                        .frame(width: 60)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(info.tint)
                }
            } minimal: {
                Image(systemName: info.icon).foregroundStyle(info.tint).accessibilityLabel(Text(info.title))
            }
            .keylineTint(info.tint)
            .widgetURL(info.destination)
        }
    }
}

@main
struct ZHeadscaleWidgets: WidgetBundle {
    var body: some Widget {
        ZHSVPNWidget()
        RoutersWidget()
        ZHSExitActivity()
    }
}

private struct RoutersEntry: TimelineEntry {
    let date: Date
    let snapshot: ZRoutersSnapshot?
    var selection = ZRoutersSnapshot.Selection()
}

private struct RoutersProvider: TimelineProvider {
    func placeholder(in context: Context) -> RoutersEntry {
        let now = Date()
        return .init(date: now, snapshot: .init(date: now, rows: [
            .init(name: "Роутер", online: true, accessible: true, temperature: 52, alerts: 0)
        ]))
    }
    func getSnapshot(in context: Context, completion: @escaping (RoutersEntry) -> Void) {
        completion(.init(date: Date(), snapshot: ZHSWidgetStore.readRouters()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<RoutersEntry>) -> Void) {
        let now = Date()
        let value = ZHSWidgetStore.readRouters()
        var entries = [RoutersEntry(date: now, snapshot: value, selection: ZHSWidgetStore.routerSelection())]
        if let value {
            entries.append(.init(date: value.expires, snapshot: nil))
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(900))))
    }
}

private struct RoutersOverview: View {
    @Environment(\.widgetFamily) private var family
    let entry: RoutersEntry
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let value = entry.snapshot {
                let count = family == .systemLarge ? 9 : family == .systemSmall ? 2 : 3
                let rows = entry.selection.rows(in: value)
                let pages = max(1, (rows.count + count - 1) / count)
                let offset = entry.selection.page % pages * count
                HStack {
                    Label("\(value.rows.filter(\.online).count)/\(value.rows.count)", systemImage: "wifi.router")
                        .font(.subheadline.bold()).accessibilityLabel("В сети \(value.rows.filter(\.online).count) из \(value.rows.count) роутеров")
                    Spacer()
                    Text(value.date, style: .time).font(.caption2).foregroundStyle(.secondary)
                }
                ForEach(Array(rows.dropFirst(offset).prefix(count).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 5) {
                        Image(systemName: row.online ? (row.accessible ? "circle.fill" : "lock.fill") : "wifi.slash")
                            .font(.caption2)
                            .foregroundStyle(row.online ? (row.accessible ? Color.green : .secondary) : .orange)
                            .accessibilityLabel(row.online ? (row.accessible ? "В сети" : "Нет доступа") : "Не в сети")
                        Text(row.name).lineLimit(1)
                        Spacer(minLength: 0)
                        if row.alerts > 0 { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        if let degrees = row.temperature { Text("\(degrees)°").monospacedDigit() }
                    }.font(.caption).accessibilityElement(children: .combine)
                }
                if rows.isEmpty { Text("Нет предупреждений").font(.caption2) }
                HStack(spacing: 4) {
                    Button(intent: ZHSRouterFilterIntent()) {
                        Image(systemName: entry.selection.warningsOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }.accessibilityLabel(entry.selection.warningsOnly ? "Все роутеры" : "Только предупреждения")
                    if pages > 1 {
                        Spacer(minLength: 0)
                        Text("\(offset / count + 1)/\(pages)").font(.caption2)
                        Button(intent: ZHSRouterNextIntent()) { Image(systemName: "chevron.right") }
                            .accessibilityLabel("Следующая страница")
                    } else if family != .systemSmall {
                        Text(entry.selection.warningsOnly ? "Только предупреждения" : "Все роутеры").font(.caption2)
                    }
                }.buttonStyle(.bordered).controlSize(.small)
            } else {
                Label("Роутеры", systemImage: "wifi.router.fill").font(.headline)
                Text("Обновите сводку в разделе «Управление и USB».").font(.caption).foregroundStyle(.secondary)
            }
        }
        .privacySensitive()
        .frame(maxWidth: .infinity, alignment: .leading)
        .containerBackground(for: .widget) { Color(uiColor: .secondarySystemGroupedBackground) }
        .widgetURL(URL(string: "zheadscale://routers"))
    }
}

private struct RoutersWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ZRoutersSnapshot.kind, provider: RoutersProvider()) { entry in
            RoutersOverview(entry: entry)
        }
        .configurationDisplayName("Мои роутеры")
        .description("Доступность, температура и предупреждения последней сводки TailscaleKeen.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
