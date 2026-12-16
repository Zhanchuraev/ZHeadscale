#if os(iOS)
import SwiftUI

struct H2TServerSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var useCustom: Bool
    @State private var server: String
    @State private var name: String
    @State private var authKey = ""
    @State private var error = ""
    @State private var waiting = false
    @State private var advanced = false
    @FocusState private var editingName: Bool

    private var destination: String? {
        H2TServerAddress.normalize(useCustom ? server : (H2TServerAddress.personal ?? ""))
    }
    let connect: (String, String, String, @escaping (String?) -> Void) -> Void

    init(address: String, lastCustom: String, deviceName: String,
         connect: @escaping (String, String, String, @escaping (String?) -> Void) -> Void) {
        let current = H2TServerAddress.normalize(address)
        let custom = current != nil && current != H2TServerAddress.personal
        _useCustom = State(initialValue: custom || H2TServerAddress.personal == nil)
        _server = State(initialValue: custom ? (current ?? "") : lastCustom)
        _name = State(initialValue: deviceName)
        self.connect = connect
    }

    var body: some View {
        H2TNavigation {
            Form {
                Section {
                    HStack(spacing: 12) {
                        ZAppMark(size: 48)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("ZHeadscale").font(.title2.bold())
                            Text("Подключите устройство к своей сети Headscale.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                }
                Section("Сервер Headscale") {
                    if H2TServerAddress.personal != nil {
                        Picker("Сервер", selection: $useCustom) {
                            Text("Мой сервер").tag(false)
                            Text("Другой сервер").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    if useCustom {
                        TextField("Домен или HTTPS-адрес", text: $server)
                            .h2tInput(url: true)
                            .textContentType(.URL)
                            .submitLabel(.done)
                        if let destination {
                            Label(H2TServerAddress.displayName(destination), systemImage: "link")
                                .font(.footnote).foregroundStyle(.secondary)
                        } else if !server.isEmpty {
                            Text("Введите домен или HTTPS-адрес без пути.").font(.footnote).foregroundStyle(.orange)
                        }
                    } else if let address = H2TServerAddress.personal {
                        H2TLabelRow("Адрес", value: H2TServerAddress.displayName(address))
                    }
                }
                Section {
                    DisclosureGroup("Имя устройства и ключ", isExpanded: $advanced) {
                        TextField("Имя устройства", text: $name)
                            .h2tInput()
                            .focused($editingName)
                        SecureField("Ключ подключения (необязательно)", text: $authKey)
                            .h2tInput()
                        Text("Без ключа приложение предложит зарегистрировать устройство через браузер.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                if !error.isEmpty { Text(error).foregroundStyle(.red) }
                Section {
                    Button(action: submit) {
                        HStack {
                            Spacer()
                            if waiting { ProgressView() }
                            Text(waiting ? "Подключение…" : "Подключиться").fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(waiting || destination == nil)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }
            .disabled(waiting)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: destination) { _, _ in
                // A one-time key belongs only to the server for which it was entered.
                authKey = ""
                error = ""
            }
            .navigationTitle("Подключение")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.disabled(waiting)
                }
            }
            .interactiveDismissDisabled(waiting)
        }
    }

    private func submit() {
        guard !waiting, let address = destination else {
            error = "Введите домен или HTTPS-адрес Headscale. Например, vpn.example.org."
            return
        }
        let hostname = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostname.isEmpty else {
            advanced = true
            editingName = true
            error = "Укажите имя устройства."
            return
        }
        error = ""
        waiting = true
        let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
        authKey = ""
        connect(address, hostname, key) { message in
            waiting = false
            error = message ?? ""
            if message == nil { dismiss() }
        }
    }
}
#endif
