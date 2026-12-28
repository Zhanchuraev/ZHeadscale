#if os(iOS)
import SwiftUI
import Charts

struct ZKeenHistory: View {
    @ObservedObject var manager: ZKeenManager
    let routerName: String
    @State private var period = "hour"
    @State private var history: ZKeen.History?

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            Section {
                Picker("Период", selection: $period) {
                    Text("Час").tag("hour")
                    Text("Сутки").tag("day")
                    Text("Неделя").tag("week")
                }.pickerStyle(.segmented)
                Button("Обновить") { load() }
            } header: { Text(routerName) } footer: {
                Text("Панель измеряет загрузку процессора и памяти, температуру и скорость трафика интерфейса. Пропущенные интервалы остаются пустыми.")
            }
            if let history {
                if history.points.isEmpty { Text("Панель пока не накопила измерений.") }
                else {
                    ForEach(ZKeen.History.Metric.allCases, id: \.rawValue) { metric in
                        ZMetricChart(metric: metric, samples: history.samples(metric))
                    }
                }
            }
        }
        .navigationTitle("История роутера")
        .disabled(manager.busy)
        .onAppear { if history == nil { load() } }
        .onChange(of: period) { _, _ in load() }
    }

    private func load() {
        let wanted = period
        manager.run {
            history = nil
            let data: ZKeen.History = try await manager.api.read("monitor/history", query: ["period": wanted])
            guard period == wanted else { throw ZKeenError.changed }
            history = try data.checked(wanted)
        }
    }
}

private struct ZMetricChart: View {
    let metric: ZKeen.History.Metric
    let samples: [ZKeen.History.Sample]

    var body: some View {
        Section(metric.rawValue + " · " + metric.unit) {
            if let last = samples.last {
                if samples.count > 1 {
                    Chart {
                        ForEach(samples) { sample in
                            LineMark(x: .value("Время", Date(timeIntervalSince1970: Double(sample.id))),
                                     y: .value(metric.rawValue, sample.value),
                                     series: .value("Интервал", sample.segment))
                                .foregroundStyle(metric == .tx ? Color.indigo : Color.teal)
                                .interpolationMethod(.linear)
                        }
                    }
                    .frame(height: 126)
                    .accessibilityLabel(Text(metric.rawValue + " · " + metric.unit))
                }
                LabeledContent {
                    Text(String(format: "%.2f", last.value) + " " + metric.unit).monospacedDigit()
                } label: { Text(Date(timeIntervalSince1970: Double(last.id)), style: .relative) }
                if let highest = samples.map(\.value).max() {
                    LabeledContent("Максимум за период", value: String(format: "%.2f", highest) + " " + metric.unit)
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else { Text("Нет измерений").foregroundStyle(.secondary) }
        }
    }
}

// Use the router's guarded, revision-bound fleet commands. Do not construct
// raw LAN settings or overwrite an individual client's grants.
struct ZKeenGroups: View {
    @ObservedObject var manager: ZKeenManager
    let target: String
    let realm: String
    let access: ZKeen.GroupAccess
    let devices: [ZKeen.LANDevice]
    let command: (String, [String: Any], String) -> Void
    var body: some View {
        Section {
            ForEach(access.policies) { rule in
                ZGroupControls(rule: rule, access: access, devices: devices, command: command)
            }
            ZGroupImport(manager: manager, target: target, realm: realm, access: access, devices: devices, command: command)
        } header: { Text("Групповые политики") }
        footer: { Text("Состав действующей группы фиксирован. Можно отключать её источники и менять DNS. Для копирования выберите другой роутер и политику. Проверьте изменения и подтвердите связь в течение двух минут.") }
    }
}

private struct ZGroupControls: View {
    let rule: ZKeen.Group
    let access: ZKeen.GroupAccess
    let devices: [ZKeen.LANDevice]
    let command: (String, [String: Any], String) -> Void
    @State private var keep: Set<String>?
    @State private var dns: Bool?
    private var selected: Set<String> { keep ?? Set(rule.sources) }
    private var canDNS: Bool { selected.contains { rule.lists[$0]?.isEmpty == false } }
    private var useDNS: Bool { canDNS && (dns ?? rule.dns) }
    var body: some View {
        DisclosureGroup(rule.name) {
            if let ids = access.editable(rule, devices: devices) {
                Text(ids.joined(separator: "\n")).font(.caption.monospaced())
                ForEach(rule.sources, id: \.self) { source in
                    Toggle(isOn: Binding(get: { selected.contains(source) }, set: { on in
                        var next = selected
                        if on { next.insert(source) } else { next.remove(source) }
                        keep = next
                    })) {
                        Text(verbatim: source)
                        Text(rule.lists[source].map { "Списков · \($0.count)" } ?? "Все маршруты")
                    }
                }
                Toggle("DNS группы", isOn: Binding(get: { useDNS }, set: { dns = $0 })).disabled(!canDNS)
                if selected.isEmpty { Text("Внешние маршруты группы будут закрыты.").foregroundStyle(.orange) }
                Button("Проверить изменения группы") {
                    if let values = rule.narrowed(selected, dns: useDNS) { command("group", values, rule.name) }
                }.disabled(rule.narrowed(selected, dns: useDNS) == nil)
            } else { Text("Панель разрешает использовать эту группу только как шаблон.") }
        }
    }
}

private struct ZGroupImport: View {
    @ObservedObject var manager: ZKeenManager
    let target: String
    let realm: String
    let access: ZKeen.GroupAccess
    let devices: [ZKeen.LANDevice]
    let command: (String, [String: Any], String) -> Void
    @State private var source: ZKeen.Control?
    @State private var rule: ZKeen.Group?
    @State private var chosen = Set<String>()
    private var candidates: [ZKeen.Router] {
        (manager.fleet?.routers ?? []).filter {
            $0.id != target && $0.online && $0.accessible && ($0.role == "admin" || $0.id == manager.api.endpoint.id)
        }
    }
    var body: some View {
        DisclosureGroup("Скопировать с другого роутера") {
            if candidates.isEmpty { Text("Нет других доступных роутеров с правами администратора.") }
            ForEach(candidates) { router in
                Button(router.title + " · " + router.ip) {
                    source = nil; rule = nil; chosen = []
                    manager.run {
                        let value: ZKeen.Control = try await manager.api.read("fleet-control", ["source": router.id, "realm": realm])
                        guard value.source == router.id, value.pending == nil else { throw ZKeenError.changed }
                        source = value
                    }
                }
            }
            if let source {
                let policies = source.network.access?.policies ?? []
                if policies.isEmpty { Text("Нет доступных политик.") }
                ForEach(policies) { group in
                    Button("Политика · " + group.name) {
                        rule = group
                        chosen = Set(access.members[group.name] ?? [])
                    }
                }
                if let rule { review(rule, source: source) }
            }
        }
    }

    @ViewBuilder private func review(_ group: ZKeen.Group, source: ZKeen.Control) -> some View {
        Text(group.name + (group.dns ? " · DNS включён" : " · DNS выключен"))
        ForEach(group.sources, id: \.self) { id in
            Text(id + " · " + (group.lists[id]?.joined(separator: ", ") ?? "Все списки")).font(.footnote)
        }
        if access.policies.contains(where: { $0.name == group.name }) {
            Text("Состав группы сохраняется · " + chosen.sorted().joined(separator: ", "))
        } else {
            ForEach(devices.filter { !$0.grouped && $0.mode != "deny" }) { device in
                Toggle(device.id, isOn: Binding(get: { chosen.contains(device.id) }, set: { on in
                    if on { chosen.insert(device.id) } else { chosen.remove(device.id) }
                }))
            }
        }
        let values = group.copy(from: source, to: target, chosen: chosen, devices: devices, access: access)
        Button("Проверить копирование политики") {
            if let values { command("policy", values, "Копирование · " + group.name) }
        }.disabled(values == nil)
    }
}

struct ZKeenCatalogView: View {
    @ObservedObject var manager: ZKeenManager
    let router: String
    @State private var base: ZKeen.Catalog?
    @State private var rows = [ZKeen.CatalogRow]()
    @State private var plan: ZKeen.Plan?
    @State private var editing: Edit?
    private struct Edit: Identifiable {
        let id = UUID()
        let index: Int?
        let row: ZKeen.CatalogRow
    }
    private var dirty: Bool {
        guard let base, let saved = try? base.editable() else { return false }
        return saved != rows
    }
    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            if let base {
                Section {
                    ForEach(rows.indices, id: \.self) { i in
                        Button { editing = Edit(index: i, row: rows[i]) } label: {
                            VStack(alignment: .leading) {
                                Text(verbatim: rows[i].title)
                                Text((rows[i].enabled ? "Включён" : "Выключен") + " · \(rows[i].entries.count) записей")
                                    .foregroundStyle(.secondary).font(.footnote)
                            }
                        }
                    }
                    Button("Добавить список") {
                        editing = Edit(index: nil, row: .init(kind: "list", name: "", enabled: false, entries: [], policy: "system"))
                    }
                } header: { Text(router) } footer: {
                    Text("Правки остаются на телефоне до проверки и подтверждения плана. Изменения каталога применяются сразу без таймера отката.")
                }
                Button("Проверить изменения") { preview(base) }.disabled(!dirty)
                if dirty { Button("Сбросить правки", role: .destructive) { rows = (try? base.editable()) ?? rows } }
            }
            Button("Обновить с роутера") { manager.run { try await load() } }.disabled(dirty)
        }
        .disabled(manager.busy)
        .navigationTitle("Списки роутера")
        .onAppear { if base == nil { manager.run { try await load() } } }
        .sheet(item: $editing) { item in
            ZKeenRowEditor(initial: item.row, existing: item.index != nil) { next in
                if let index = item.index {
                    if let next { rows[index] = next } else { rows.remove(at: index) }
                } else if let next { rows.append(next) }
            }
        }
        .sheet(item: $plan) { preview in
            NavigationStack {
                List {
                    Section(router) { Text(preview.message ?? "") }
                    ForEach(preview.changes.indices, id: \.self) { i in
                        let change = preview.changes[i]
                        Section(change.name) {
                            Text("Было · " + change.before).foregroundStyle(.secondary)
                            Text("Станет · " + change.after)
                        }
                    }
                    Button("Применить на роутере") { apply(preview) }
                    Button("Отмена", role: .cancel) {
                        plan = nil
                        manager.run { let _: ZKeen.Acknowledgement = try await manager.api.read("actions/cancel", ["plan_id": preview.id]) }
                    }
                }
                .navigationTitle("Проверка изменений")
                .disabled(manager.busy)
            }
        }
    }

    private func load() async throws {
        base = nil
        let fresh: ZKeen.Catalog = try await manager.api.read("public-routes")
        rows = try fresh.editable()
        base = fresh
    }
    private func preview(_ prior: ZKeen.Catalog) {
        let wanted = rows
        manager.run {
            let body = try prior.params(wanted)
            let result: ZKeen.Plan = try await manager.api.read("actions/plan", ["action": "public_routes", "params": body])
            guard base?.revision == prior.revision, wanted == rows else { throw ZKeenError.changed }
            plan = try ZKeen.Catalog.review(result, wanted: wanted)
        }
    }
    private func apply(_ preview: ZKeen.Plan) {
        guard let prior = base, plan?.id == preview.id else { return }
        plan = nil
        let wanted = rows
        manager.run {
            try await manager.verifySelection()
            let current: ZKeen.Catalog = try await manager.api.read("public-routes")
            guard current.revision == prior.revision, !current.pending, !current.drift else { throw ZKeenError.changed }
            let reviewed = try ZKeen.Catalog.review(preview, wanted: wanted)
            base = nil
            try await manager.perform(reviewed)
            manager.notice = ""
            try await load()
            guard rows == wanted else { manager.notice = ""; throw ZKeenError.pending }
            manager.notice = "Состав списков проверен на роутере."
        }
    }
}

private struct ZKeenRowEditor: View {
    let initial: ZKeen.CatalogRow
    let existing: Bool
    let save: (ZKeen.CatalogRow?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var entries = ""
    @State private var enabled = false
    @State private var policy = ""
    @State private var compact = false
    @State private var deleting = false
    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $name)
                Toggle("Включён", isOn: $enabled)
                if initial.kind == "list" {
                    TextField("Политика", text: $policy).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Text("Для системного маршрута укажите system. Для политики Keenetic введите её идентификатор с префиксом «policy:».").font(.footnote)
                    Toggle("Объединять соседние подсети", isOn: $compact)
                }
                Section("По одной записи в строке") {
                    TextEditor(text: $entries).font(.body.monospaced()).frame(minHeight: 160)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Button("Сохранить в черновике") {
                    var row = initial
                    row.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    row.enabled = enabled
                    if row.kind == "list" { row.policy = policy; row.compact = compact ? true : nil }
                    row.entries = entries.components(separatedBy: .newlines).map {
                        $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    }.filter { !$0.isEmpty }
                    save(row)
                    dismiss()
                }.disabled(entries.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           initial.kind != "ipv4" && name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if existing { Button("Убрать из каталога", role: .destructive) { deleting = true } }
            }
            .onAppear {
                name = initial.name; entries = initial.entries.joined(separator: "\n")
                enabled = initial.enabled; policy = initial.policy ?? ""; compact = initial.compact == true
            }
            .navigationTitle(existing ? "Изменить список" : "Новый список")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .confirmationDialog("Убрать список из черновика?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Убрать", role: .destructive) { save(nil); dismiss() }
            }
        }
    }
}
#endif
