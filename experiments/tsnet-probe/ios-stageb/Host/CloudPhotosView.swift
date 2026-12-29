#if os(iOS)
import SwiftUI
import PhotosUI

func zPhotoText(_ ru: String, _ en: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("ru") == true ? ru : en
}

private extension ZCloudFailure {
    var explanation: String {
        switch self {
        case .address: return zPhotoText("Введите прямой HTTPS-адрес WebDAV без логина и параметров.", "Enter a direct HTTPS WebDAV address without credentials or a query.")
        case .login: return zPhotoText("Проверьте логин WebDAV.", "Check the WebDAV username.")
        case .password: return zPhotoText("Введите пароль облака.", "Enter your cloud password.")
        case .keychain: return zPhotoText("Связка ключей недоступна. Разблокируйте устройство.", "Keychain unavailable. Unlock your device.")
        case .permission: return zPhotoText("Разрешите доступ к фото в настройках iOS.", "Allow photo access in iOS Settings.")
        case .access: return zPhotoText("Проверьте логин, пароль и права WebDAV.", "Check your WebDAV credentials and permissions.")
        case .space: return zPhotoText("Проверьте квоту и размер файла.", "Check your quota and file size.")
        case .storage: return zPhotoText("Не удалось сохранить историю на устройстве.", "Could not save your history on this device.")
        case .duplicate: return zPhotoText("Файл с таким именем уже есть.", "A file with this name exists.")
        case .conflict: return zPhotoText("Размер не совпал или файл изменился. Замена отменена.", "Size mismatch or file changed. No replacement was requested.")
        case .photo: return zPhotoText("Некоторые оригиналы недоступны. Загрузите их из iCloud на устройство и повторите.", "Some originals are unavailable. Download them from iCloud to this device and retry.")
        case .oversized: return zPhotoText("Размер одного фото ограничен 256 МиБ.", "Maximum photo size is 256 MiB.")
        case .endpoint: return zPhotoText("Проверьте адрес WebDAV и доступ к папке. Перенаправления запрещены.", "Check the WebDAV address and folder. Redirects are blocked.")
        case .offline: return zPhotoText("Проверьте подключение, сертификат HTTPS и доступность сервера.", "Check your connection, the HTTPS certificate and the server.")
        case .unavailable: return zPhotoText("Сервер не подтвердил загрузку. Повторите позже.", "Upload not confirmed by the server. Try again later.")
        case .cancelled: return zPhotoText("Передача остановлена.", "Transfer stopped.")
        }
    }
}

struct ZCloudPhotosView: View {
    @ObservedObject private var cloud = ZCloudPhotos.shared
    @State private var address = ""
    @State private var login = ""
    @State private var password = ""
    @State private var cellular = false
    @State private var confirmAuto = false
    @State private var confirmForget = false
    @State private var connecting = false

    var body: some View {
        Form {
            if cloud.connected {
                account
                selected
                automatic
            } else {
                connection
            }
            if cloud.busy {
                Section {
                    if cloud.total > 0 {
                        ProgressView(value: Double(cloud.progress), total: Double(cloud.total)) {
                            Text("\(cloud.progress) / \(cloud.total)")
                        }
                    } else { ProgressView() }
                    if !connecting {
                        Button(zPhotoText("Остановить передачу", "Stop transfer"), role: .cancel) { cloud.cancel() }
                    }
                }
            }
            if let error = cloud.failure {
                Section {
                    Label(error.explanation, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    if error == .permission, let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link(zPhotoText("Открыть настройки", "Open Settings"), destination: settings)
                    }
                }
            }
            if cloud.connected {
                history
                Section {
                    Button(zPhotoText("Забыть подключение", "Forget connection"), role: .destructive) {
                        confirmForget = true
                    }.disabled(cloud.busy)
                }
            }
        }
        .navigationTitle(zPhotoText("Фото в облаке", "Cloud photos"))
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { password = "" }
        .confirmationDialog(zPhotoText("Включить автозагрузку новых фото?", "Enable automatic uploads of new photos?"),
                            isPresented: $confirmAuto, titleVisibility: .visible) {
            Button(zPhotoText("Включить", "Enable")) { Task { await cloud.setAutomatic(true) } }
        } message: {
            Text(zPhotoText("На выбранный сервер будут отправляться доступные приложению оригиналы новых снимков, включая скриншоты и метаданные с геопозицией. Старые фото и видео не отправляются.",
                            "New, accessible original photos, including screenshots and location metadata, will be sent to the selected server. Existing photos and videos are excluded."))
        }
        .confirmationDialog(zPhotoText("Забыть аккаунт и историю на устройстве?", "Forget the account and history on this device?"),
                            isPresented: $confirmForget, titleVisibility: .visible) {
            Button(zPhotoText("Забыть", "Forget"), role: .destructive) { cloud.forget() }
        } message: {
            Text(zPhotoText("Автозагрузка выключится. Файлы в облаке сохранятся.",
                            "Automatic uploads will stop. Cloud files will be kept."))
        }
    }

    private var connection: some View {
        Section {
            TextField(zPhotoText("Адрес WebDAV", "WebDAV address"), text: $address,
                      prompt: Text("https://dav.example.org:8443/"))
                .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
            TextField(zPhotoText("Логин облака", "Cloud username"), text: $login)
                .textInputAutocapitalization(.never).textContentType(.username).autocorrectionDisabled()
            SecureField(zPhotoText("Пароль облака", "Cloud password"), text: $password)
                .textContentType(.password)
            Toggle(zPhotoText("Сотовые данные", "Cellular data"), isOn: $cellular)
            Button {
                connecting = true
                Task {
                    await cloud.connect(address: address, login: login, password: password, cellular: cellular)
                    password = ""
                    connecting = false
                }
            } label: {
                Label(zPhotoText("Проверить и подключить", "Verify and connect"), systemImage: "lock.icloud")
            }
            .disabled(address.isEmpty || login.isEmpty || password.isEmpty)
        } header: {
            Text("WebDAV · HTTPS")
        } footer: {
            Text(zPhotoText("Скопируйте адрес WebDAV в разделе «Облако» на роутере. Используйте отдельную учётную запись облака. Пароль хранится в связке ключей этого устройства.",
                            "Copy the WebDAV URL from Cloud on your router. Use a separate cloud account. The password stays in this device’s Keychain."))
        }
        .disabled(cloud.busy || connecting)
        .privacySensitive()
    }

    private var account: some View {
        Section {
            Label(cloud.login, systemImage: "person.crop.circle")
            Text(cloud.address).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            Label("ZHeadscale Photos", systemImage: "folder")
            Label(cloud.cellular ? zPhotoText("Сотовые данные разрешены", "Cellular allowed") :
                    zPhotoText("Без сотовой сети", "No cellular data"), systemImage: "network")
                .font(.subheadline)
        }.privacySensitive()
    }

    private var selected: some View {
        Section {
            PhotosPicker(selection: $cloud.selection, maxSelectionCount: 24, matching: .images, preferredItemEncoding: .current) {
                Label(zPhotoText("Выбрать фотографии", "Choose photos"), systemImage: "photo.on.rectangle")
            }
            if !cloud.selection.isEmpty {
                Button { cloud.startSelected() } label: {
                    Label(zPhotoText("Загрузить", "Upload") + " (\(cloud.selection.count))", systemImage: "icloud.and.arrow.up")
                }
                Button(zPhotoText("Снять выбор", "Clear selection")) { cloud.selection = [] }
            }
        } header: {
            Text(zPhotoText("Ручная загрузка", "Manual upload"))
        } footer: {
            Text(zPhotoText("До 24 фото за раз. Файлы могут содержать геопозицию. Файлы с тем же именем не заменяются.",
                            "Up to 24 photos at a time. Files may contain location data. Existing files are never replaced."))
        }.disabled(cloud.busy)
    }

    private var automatic: some View {
        Section {
            Toggle(zPhotoText("Новые фото", "New photos"), isOn: Binding(
                get: { cloud.since != nil },
                set: { enabled in
                    if enabled { confirmAuto = true }
                    else { Task { await cloud.setAutomatic(false) } }
                }))
            if let date = cloud.since {
                LabeledContent(zPhotoText("С даты", "Since"), value: date.formatted(date: .abbreviated, time: .shortened))
                if !cloud.scheduled {
                    Text(zPhotoText("Фоновая задача недоступна. Откройте приложение для загрузки.", "Background scheduling unavailable. Open the app to upload."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(zPhotoText("Проверить и повторить", "Check and retry")) { cloud.tryAgain() }
            }
        } header: {
            Text(zPhotoText("Автозагрузка", "Automatic uploads"))
        } footer: {
            Text(zPhotoText("Проверка при открытии и в фоне по решению iOS. На устройстве должны быть оригиналы, если сотовая передача запрещена. Видео и скрытые фото исключены.",
                            "Checks on opening and when iOS allows background work. Keep originals on this device when cellular data is off. Videos and hidden photos are excluded."))
        }.disabled(cloud.busy)
    }

    @ViewBuilder private var history: some View {
        if !cloud.history.isEmpty {
            Section(zPhotoText("Последние передачи", "Recent transfers")) {
                ForEach(cloud.history) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.time.formatted(date: .abbreviated, time: .shortened)).font(.subheadline.weight(.medium))
                        let size = ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file)
                        Text(zPhotoText("Загружено \(item.count) · \(size) · Пропущено \(item.skipped)",
                                        "Uploaded \(item.count) · \(size) · Skipped \(item.skipped)"))
                            .font(.footnote).foregroundStyle(.secondary)
                        if let issue = item.issue, let reason = ZCloudFailure(rawValue: issue) {
                            Text(reason.explanation).font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }
            }
        }
    }
}
#endif
