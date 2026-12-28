import Foundation

// The router downloads the public feed. Its URL never becomes a request
// destination for the authenticated panel client.
enum ZGeo {
    struct Source: Equatable, Decodable {
        let url: String
        let format, group: String?
        init(_ line: String) {
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            url = parts.last ?? ""
            format = parts.count == 1 ? nil : parts.count == 3 ? parts[0].lowercased() : "invalid"
            group = parts.count == 3 ? parts[1].uppercased() : nil
        }
        var body: [String: String] {
            var fields = ["url": url]
            fields["format"] = format
            fields["group"] = group
            return fields
        }
        var label: String { [format, group, url].compactMap { $0 }.joined(separator: " ") }
        var valid: Bool {
            if format != nil || group != nil {
                guard let format, let group, ["geosite","geoip"].contains(format),
                      (1...80).contains(group.utf8.count),
                      group.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || [33,45,46,95].contains($0) })
                else { return false }
            }
            guard url.utf8.count <= 2048, !url.contains(where: { $0.isWhitespace || $0 == "\\" }),
                  let u = URLComponents(string: url), u.scheme?.lowercased() == "https",
                  u.host?.isEmpty == false, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else { return false }
            return true
        }
    }

    struct Spec: Equatable, Decodable {
        let kind: String
        let names: [String]
        let hours: Int
        let url, format, group: String?

        let extra: [Source]?
        let exclude: [String]?

        init(name: String, address: String, mode: String, code: String, period: Int,
             more: String = "", exclusions: String = "") {
            func lines(_ raw: String) -> [String] {
                raw.split(whereSeparator: { $0.isNewline }).map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            let feeds = lines(more)
            let omitted = lines(exclusions)
            extra = feeds.isEmpty ? nil : feeds.map { Source($0) }
            exclude = omitted.isEmpty ? nil : omitted
            kind = "url"
            names = [name.trimmingCharacters(in: .whitespacesAndNewlines)]
            url = address.trimmingCharacters(in: .whitespacesAndNewlines)
            format = mode
            group = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            hours = period
        }

        var valid: Bool {
            guard kind == "url", names.count == 1, let name = names.first, (1...64).contains(name.count),
                  name.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .control && $0.properties.generalCategory != .format }),
                  let format, ["geosite", "geoip"].contains(format), let group, (1...80).contains(group.utf8.count),
                  group.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || [33,45,46,95].contains($0) }),
                  (extra ?? []).count <= 3, (extra ?? []).allSatisfy({ $0.valid }),
                  (exclude ?? []).count <= 128,
                  (exclude ?? []).allSatisfy({ !$0.contains("#") && $0.utf8.count <= 255 }),
                  [0,1,6,24].contains(hours), let url, url.utf8.count <= 2048,
                  !url.contains(where: { $0.isWhitespace || $0 == "\\" }),
                  let u = URLComponents(string: url), u.scheme?.lowercased() == "https",
                  u.host?.isEmpty == false, u.user == nil, u.password == nil, u.query == nil, u.fragment == nil else { return false }
            return true
        }
        var body: [String: Any] {
            var result: [String: Any] = ["kind": kind, "names": names, "hours": hours,
                                         "url": url ?? "", "format": format ?? "", "group": group ?? ""]
            if let extra { result["extra"] = extra.map(\.body) }
            if let exclude { result["exclude"] = exclude }
            return result
        }
        var sources: String {
            ([url ?? ""] + (extra ?? []).map(\.label)).joined(separator: "\n")
        }
        var summary: String {
            let mode = format == "geoip" ? "GeoIP" : "GeoSite"
            let period = hours == 0 ? "вручную" : "каждые \(hours) ч"
            return "\(mode) · \(group ?? "") · \(period)"
        }
    }

    struct Contents: Decodable {
        let name: String
        let entries: [String]
    }
    struct Draft: Decodable {
        let spec: Spec
        let lists: [Contents]
        let bound: String?
        let changed: Int64
        let failed, paused: Bool?
        var linked: Bool { bound?.isEmpty == false }
        func canFollow(on version: String) -> Bool {
            spec.valid && !linked && spec.hours > 0 && failed != true && ZKeen.supportsLocalTrial(version)
        }
    }
    struct State: Decodable {
        let revision, realm: String
        let drafts: [String: Draft]
        func checked(for expected: String) throws -> State {
            guard !realm.isEmpty, realm == expected, ZKeen.hex(revision, 64), drafts.count <= 16,
                  drafts.keys.allSatisfy({ ZKeen.hex($0,64) }) else { throw ZKeenError.changed }
            return self
        }
        var ids: [String] {
            drafts.keys.filter { drafts[$0]?.spec.valid == true }.sorted()
        }
        func confirmed(_ fields: [String: Any]) -> Bool {
            guard let op = fields["op"] as? String else { return false }
            if op == "save", let body = fields["spec"] as? [String: Any],
               let bytes = try? JSONSerialization.data(withJSONObject: body),
               let spec = try? JSONDecoder().decode(Spec.self, from: bytes) {
                return matches(spec)?.spec == spec
            }
            guard let id = fields["id"] as? String else { return false }
            if op == "delete" { return drafts[id] == nil }
            guard let row = drafts[id] else { return false }
            switch op {
            case "pause": return !row.linked && row.spec.hours == 0
            case "follow": return row.linked
            case "unfollow": return !row.linked
            default: return false
            }
        }
        func matches(_ spec: Spec) -> Draft? {
            drafts.values.first { draft in
                draft.spec.url == spec.url && draft.spec.names == spec.names &&
                draft.spec.group == spec.group && draft.spec.format == spec.format &&
                draft.spec.extra == spec.extra && draft.spec.exclude == spec.exclude
            }
        }
    }
    struct Preview: Decodable {
        let receipt: String
        let lists: [Contents]
        func checked(_ spec: Spec) throws -> Preview {
            guard spec.valid, ZKeen.hex(receipt,64), lists.count == 1, lists[0].name == spec.names.first,
                  !lists[0].entries.isEmpty else { throw ZKeenError.invalid }
            return self
        }
    }
    struct Saved: Decodable { let saved: Bool }
}

#if os(iOS)
import SwiftUI

struct ZKeenGeoView: View {
    @ObservedObject var manager: ZKeenManager
    let realm: String
    let origin: ZKeen.Router
    @State private var book: ZGeo.State?
    @State private var mode = "geosite"
    @State private var name = ""
    @State private var address = ""
    @State private var group = ""
    @State private var hours = 0
    @State private var more = ""
    @State private var exclusions = ""
    @State private var preview: ZGeo.Preview?
    @State private var checkedSpec: ZGeo.Spec?
    @State private var prompt: Decision?

    private struct Decision: Identifiable {
        let id = UUID()
        let title, message: String
        let fields: [String: Any]
    }
    private var spec: ZGeo.Spec {
        .init(name: name, address: address, mode: mode, code: group, period: hours, more: more, exclusions: exclusions)
    }

    var body: some View {
        List {
            ZKeenFeedback(manager: manager)
            Button("Обновить · " + origin.title) { manager.run { try await load() } }
            if let book {
                editor(book)
                if let preview, let checkedSpec, checkedSpec == spec {
                    reviewed(preview, checkedSpec, book)
                }
                ForEach(book.ids, id: \.self) { id in
                    if let draft = book.drafts[id] {
                        saved(draft, id, book.revision)
                    }
                }
            }
        }
        .navigationTitle("GeoSite и GeoIP")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if book == nil { manager.run { try await load() } } }
        .alert(item: $prompt) { item in
            Alert(title: Text(item.title), message: Text(item.message),
                  primaryButton: .default(Text("Подтвердить")) { commit(item) },
                  secondaryButton: .cancel(Text("Отмена")))
        }
    }

    private func editor(_ book: ZGeo.State) -> some View {
        Section {
            Picker("База V2Fly", selection: $mode) {
                Text("GeoSite").tag("geosite")
                Text("GeoIP").tag("geoip")
            }
            TextField("Имя списка", text: $name)
            TextField("https://example.org/list.dat", text: $address)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            TextField("Код группы · YOUTUBE или DE", text: $group).autocorrectionDisabled()
            if ZKeen.supportsLocalTrial(origin.version) {
                DisclosureGroup("Дополнительные источники и исключения") {
                    Text("До трёх ссылок, по одной в строке. Перед ссылкой на .dat укажите формат и группу, например geosite VIDEO.").font(.footnote)
                    TextField("Другие HTTPS-адреса", text: $more, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("До 128 исключений, по одному в строке", text: $exclusions, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            Picker("Обновлять черновик", selection: $hours) {
                Text("Вручную").tag(0)
                Text("Каждый час").tag(1)
                Text("Каждые 6 часов").tag(6)
                Text("Раз в сутки").tag(24)
            }
            Button("Проверить на роутере") { check(spec, book.revision) }
                .disabled(!spec.valid || manager.busy || book.matches(spec)?.linked == true)
            if book.matches(spec)?.linked == true {
                Text("Сначала отключите автозамену для этой подписки.")
            }
        } header: { Text("Загрузить или обновить") }
        footer: { Text("Укажите общедоступный HTTPS-адрес без пароля, параметров и редиректов. Роутер отберёт поддерживаемые записи из группы. Проверьте результат до сохранения.") }
    }

    private func reviewed(_ result: ZGeo.Preview, _ input: ZGeo.Spec, _ book: ZGeo.State) -> some View {
        Section("Предпросмотр") {
            Text(input.summary)
            sourceDetails(input)
            contents(result.lists)
            Button("Сохранить черновик") {
                prompt = Decision(title: "Сохранить на роутере " + origin.title + "?",
                                  message: input.names[0] + "\n" + input.summary + "\nЗаменит соответствующий черновик. Действующие маршруты сохранятся.",
                                  fields: ["op": "save", "revision": book.revision, "spec": input.body, "receipt": result.receipt])
            }
        }
    }

    private func saved(_ row: ZGeo.Draft, _ id: String, _ revision: String) -> some View {
        let input = row.spec
        return Section {
            Text(input.summary)
            sourceDetails(input)
            Text(Date(timeIntervalSince1970: Double(row.changed)), style: .relative).font(.caption)
            if row.failed == true { Text("Ошибка последнего обновления").foregroundStyle(.orange) }
            contents(row.lists)
            if row.linked {
                Text(row.paused == true ? "Автозамена приостановлена. Проверьте опубликованный список и DNS." : "Автозамена включена")
                action("Отключить автозамену", "unfollow", id, revision, row, "Дальше обновляется только черновик.")
            } else {
                Button("Изменить расписание или проверить снова") {
                    mode = input.format ?? "geosite"
                    name = input.names[0]
                    address = input.url ?? ""
                    group = input.group ?? ""
                    more = (input.extra ?? []).map(\.label).joined(separator: "\n")
                    exclusions = (input.exclude ?? []).joined(separator: "\n")
                    hours = input.hours
                    preview = nil
                    manager.notice = "Параметры перенесены в начало страницы. Проверьте и сохраните черновик."
                }
                if row.canFollow(on: origin.version) {
                    action("Включить автозамену", "follow", id, revision, row,
                           "Сначала опубликуйте точную копию в панели. Будущие обновления источника заменят действующие записи без нового запроса. Доверяйте только проверенным источникам.")
                } else if input.hours > 0 && !ZKeen.supportsLocalTrial(origin.version) {
                    Text("Для автозамены нужен TailscaleKeen 7.0.0 или новее.").font(.footnote)
                }
            }
            if input.hours > 0 {
                action("Остановить расписание", "pause", id, revision, row, "Автозамена также отключится. Черновик останется.")
            }
            action("Удалить задание", "delete", id, revision, row, "Черновик и расписание будут удалены. Опубликованные маршруты сохранятся.")
        } header: { Text(input.names[0]).textCase(nil) }
    }

    @ViewBuilder private func sourceDetails(_ input: ZGeo.Spec) -> some View {
        Text(verbatim: input.sources).font(.footnote).foregroundStyle(.secondary)
        if let excluded = input.exclude {
            DisclosureGroup("Исключения · \(excluded.count)") {
                Text(verbatim: excluded.joined(separator: "\n")).font(.footnote)
            }
        }
    }

    private func action(_ title: String, _ op: String, _ id: String, _ revision: String, _ row: ZGeo.Draft, _ warning: String) -> some View {
        Button(title) {
            let description = [origin.title, row.spec.names[0], row.spec.sources, warning].joined(separator: "\n")
            prompt = Decision(title: title + "?", message: description, fields: ["op": op, "revision": revision, "id": id])
        }.disabled(manager.busy)
    }
    private func contents(_ lists: [ZGeo.Contents]) -> some View {
        let entries = lists.first?.entries ?? []
        return NavigationLink {
            List(entries, id: \.self) { value in Text(verbatim: value).font(.footnote.monospaced()) }
                .navigationTitle(lists.first?.name ?? "Записи")
        } label: { Text("Посмотреть записи · \(entries.count)") }
    }

    private func load() async throws {
        preview = nil
        book = nil
        guard manager.api.role == "owner", manager.api.endpoint.id == origin.id else { throw ZKeenError.forbidden }
        let state: ZGeo.State = try await manager.api.read("route-sync", ["op": "view"])
        book = try state.checked(for: realm)
    }
    private func check(_ input: ZGeo.Spec, _ revision: String) {
        guard input.valid else { return }
        manager.run {
            preview = nil
            let result: ZGeo.Preview = try await manager.api.read("route-sync", ["op": "preview", "revision": revision, "spec": input.body])
            checkedSpec = input
            preview = try result.checked(input)
        }
    }
    private func commit(_ item: Decision) {
        manager.run {
            guard let revision = item.fields["revision"] as? String, revision == book?.revision else { throw ZKeenError.changed }
            var fields = item.fields
            fields["confirm"] = true
            preview = nil
            book = nil
            let saved: ZGeo.Saved = try await manager.api.read("route-sync", fields)
            guard saved.saved else { throw ZKeenError.pending }
            try await load()
            guard book?.confirmed(fields) == true else { throw ZKeenError.pending }
            manager.notice = "Настройки сохранены и проверены на роутере."
        }
    }
}
#endif
