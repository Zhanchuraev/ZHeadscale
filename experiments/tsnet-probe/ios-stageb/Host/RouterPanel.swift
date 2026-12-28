#if os(iOS)
import SwiftUI
import UIKit
import WebKit
import UserNotifications

struct ZNetworkAlerts: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var enabled = ZHSWidgetStore.alertsEnabled
    @State private var busy = false
    @State private var notice = ""

    var body: some View {
        Section {
            if vpn.networkWarning {
                Label("Сбой продолжается", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            if vpn.running {
                LabeledContent("Сбоев за сеанс", value: String(vpn.incidentCount))
                if let seconds = vpn.lastIncidentSeconds {
                    LabeledContent("Последний завершённый сбой", value: "\(seconds) с")
                }
            }
            Toggle("Уведомлять о сбоях", isOn: Binding(get: { enabled }, set: change))
                .disabled(busy || ZHSWidgetStore.alertURL == nil)
        } header: {
            Text("Состояние соединения")
        } footer: {
            if ZHSWidgetStore.alertURL == nil {
                Text("Для уведомлений подпишите приложение и VPN с общей группой App Groups.")
            } else if !notice.isEmpty {
                Text(notice)
            } else {
                Text("Расширение VPN предупреждает о сбоях от 30 секунд. Не чаще одного уведомления за 15 минут.")
            }
        }
    }

    private func change(_ value: Bool) {
        busy = true
        notice = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                if value {
                    let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                    guard allowed else {
                        notice = "Разрешите уведомления для ZHeadscale в настройках iOS."
                        return
                    }
                }
                try ZHSWidgetStore.setAlerts(value)
                enabled = value
            } catch {
                notice = "Не удалось изменить настройку уведомлений."
            }
        }
    }
}

struct ZRouterDirectory: View {
    @ObservedObject var vpn: H2TVPNController
    @State private var search = ""
    private var candidates: [H2TDevice] {
        vpn.devices.filter { peer in
            !peer.selfDevice && peer.ips.contains(where: ZRouterEndpoint.address) &&
                (search.isEmpty || peer.title.localizedCaseInsensitiveContains(search) || peer.address.contains(search))
        }.sorted { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var body: some View {
        List {
            if vpn.running && !vpn.providerUnavailable {
                Section {
                    ForEach(candidates) { peer in
                        NavigationLink { ZRouterDetail(vpn: vpn, peer: peer) } label: {
                            Label {
                                Text(peer.title)
                                Text(peer.online ? peer.address : "Не в сети")
                                    .font(.footnote).foregroundStyle(.secondary)
                            } icon: { Image(systemName: peer.symbol) }
                        }.disabled(!peer.online)
                    }
                    if candidates.isEmpty { Text("Нет подходящих устройств").foregroundStyle(.secondary) }
                } header: {
                    Text("Устройства сети")
                } footer: {
                    Text("Выберите роутер с установленной панелью. Приложение не опрашивает порты других устройств.")
                }
            } else {
                Text("Подключитесь к сети Headscale, чтобы открыть панель роутера.")
            }
        }
        .searchable(text: $search, prompt: "Имя или IP")
        .refreshable { vpn.refreshDevices() }
        .navigationTitle("TailscaleKeen")
    }
}

struct ZRouterDetail: View {
    @ObservedObject var vpn: H2TVPNController
    let peer: H2TDevice
    @State private var port = "8092"
    @State private var selected: ZRouterEndpoint?
    @State private var native: ZRouterEndpoint?
    @State private var scope: String?
    @State private var owner = ""

    private func endpoint(_ page: ZRouterEndpoint.Page) -> ZRouterEndpoint? {
        guard vpn.running, !vpn.providerUnavailable, let scope,
              let value = ZRouterEndpoint(device: peer, port: port, server: scope, owner: owner, page: page),
              value.matches(vpn.devices, server: vpn.configuredServerAddress, owner: vpn.connectedIP) else { return nil }
        return value
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Устройство", value: peer.title)
                LabeledContent("IP Tailscale", value: peer.ips.first(where: ZRouterEndpoint.address) ?? "—")
                HStack {
                    Text("Порт")
                    TextField("8092", text: $port).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                }
            } footer: {
                Text("Проверьте имя и адрес перед входом. Используйте логин и пароль выбранной панели. После закрытия окна сеанс на телефоне не сохраняется.")
            }
            Section {
                Button { native = endpoint(.monitor) } label: {
                    Label("Управление и USB", systemImage: "wifi.router.fill")
                }.disabled(endpoint(.monitor) == nil)
            }
            Section {
                ForEach(ZRouterEndpoint.Page.allCases, id: \.rawValue) { page in
                    Button { selected = endpoint(page) } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(page.title)
                                Text(page.detail).font(.footnote).foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: page.icon) }
                    }
                }
            } header: { Text("Веб-интерфейс") } footer: {
                Text("Расширенные сведения о трафике, резервах и группах доступны в TailscaleKeen 8.0.0. Для веб-интерфейса нужен отдельный вход на выбранном роутере.")
            }
            .disabled(endpoint(.monitor) == nil)
            if endpoint(.monitor) == nil {
                Text("Проверьте порт и доступность роутера в этой сети. После смены VPN выберите устройство заново.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("TailscaleKeen")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if scope == nil { scope = vpn.configuredServerAddress; owner = vpn.connectedIP }
        }
        .sheet(item: $native) { panel in ZNativePanel(vpn: vpn, endpoint: panel) }
        .sheet(item: $selected) { panel in
            ZRouterSession(vpn: vpn, panel: panel)
        }
    }
}

private struct ZRouterSession: View {
    @ObservedObject var vpn: H2TVPNController
    let panel: ZRouterEndpoint
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = UUID()
    @State private var closed = false
    private var active: Bool {
        vpn.running && !vpn.providerUnavailable &&
            panel.matches(vpn.devices, server: vpn.configuredServerAddress, owner: vpn.connectedIP)
    }

    var body: some View {
        NavigationStack {
            Group {
                if active && !closed {
                    ZRouterBrowser(endpoint: panel).id(attempt)
                } else {
                    Text("Связь с выбранным роутером потеряна. Закройте окно и выберите устройство заново.")
                        .padding()
                }
            }
            .onChange(of: active) { _, valid in if !valid { closed = true } }
            .navigationTitle("\(panel.ip):\(panel.port)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Войти заново", systemImage: "arrow.clockwise") { attempt = UUID() }
                    } label: { Label("Сеанс", systemImage: "ellipsis.circle") }
                    .disabled(!active || closed)
                }
            }
        }
    }
}

// One nonpersistent web store per presentation. No JavaScript bridge,
// password extraction, cached cookies, injected credentials or LAN fallback.
private struct ZRouterBrowser: UIViewControllerRepresentable {
    let endpoint: ZRouterEndpoint
    func makeUIViewController(context: Context) -> ZRouterBrowserController {
        let controller = ZRouterBrowserController()
        controller.endpoint = endpoint
        return controller
    }
    func updateUIViewController(_ controller: ZRouterBrowserController, context: Context) {}
    static func dismantleUIViewController(_ controller: ZRouterBrowserController, coordinator: ()) {
        controller.close()
    }
}

@MainActor private final class ZRouterBrowserController: UIViewController,
    WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate, UIDocumentPickerDelegate {
    var endpoint: ZRouterEndpoint?
    private var current: WKDownload?
    private var saved: URL?
    private var pendingDialog: (() -> Void)?

    override func loadView() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = self
        browser.uiDelegate = self
        view = browser
        if let endpoint { browser.load(URLRequest(url: endpoint.url)) }
    }

    func close() {
        endpoint = nil
        let browser = viewIfLoaded as? WKWebView
        browser?.stopLoading()
        browser?.navigationDelegate = nil
        browser?.uiDelegate = nil
        pendingDialog?()
        pendingDialog = nil
        current?.cancel(nil)
        current = nil
        discardFile()
    }

    private func discardFile() {
        if let saved { try? FileManager.default.removeItem(at: saved.deletingLastPathComponent()) }
        saved = nil
    }

    private func message(_ text: String) {
        guard presentedViewController == nil, endpoint != nil else { return }
        let alert = UIAlertController(title: "TailscaleKeen", message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Закрыть", style: .cancel))
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard endpoint?.permits(navigationAction.request.url) == true else {
            decisionHandler(.cancel)
            if navigationAction.targetFrame?.isMainFrame != false { message("Переход за пределы панели запрещён.") }
            return
        }
        if navigationAction.shouldPerformDownload { decisionHandler(.download); return }
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        guard endpoint?.permits(navigationResponse.response.url) == true else { decisionHandler(.cancel); return }
        let response = navigationResponse.response as? HTTPURLResponse
        let attachment = response?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        decisionHandler(attachment || !navigationResponse.canShowMIMEType ? .download : .allow)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code != NSURLErrorCancelled {
            message("Панель не ответила. Проверьте порт, доступ к роутеру по Tailscale и правила сети.")
        }
    }

    private func dialog(_ text: String, initial: String? = nil, confirm: Bool,
                        completion: @escaping (String?) -> Void) {
        guard presentedViewController == nil, endpoint != nil, pendingDialog == nil else { completion(nil); return }
        let alert = UIAlertController(title: "TailscaleKeen", message: text, preferredStyle: .alert)
        if let initial { alert.addTextField { $0.text = initial } }
        pendingDialog = { completion(nil) }
        if confirm {
            alert.addAction(UIAlertAction(title: "Отмена", style: .cancel) { [weak self] _ in
                self?.pendingDialog?()
                self?.pendingDialog = nil
            })
        }
        alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak self, weak alert] _ in
            guard let self, self.pendingDialog != nil else { return }
            self.pendingDialog = nil
            completion(alert?.textFields?.first?.text ?? "")
        })
        present(alert, animated: true)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        dialog(message, confirm: true) { completionHandler($0 != nil) }
    }
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        dialog(message, confirm: false) { _ in completionHandler() }
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        dialog(prompt, initial: defaultText ?? "", confirm: true) { completionHandler($0) }
    }

    private func begin(_ download: WKDownload) {
        guard current == nil, saved == nil, endpoint != nil else {
            download.cancel(nil)
            message("Сначала завершите сохранение предыдущего файла.")
            return
        }
        current = download
        download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { begin(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { begin(download) }
    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest, decisionHandler: @escaping @MainActor @Sendable (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(.cancel)
    }
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename name: String,
                  completionHandler: @escaping @MainActor @Sendable (URL?) -> Void) {
        guard download === current, endpoint?.permits(response.url) == true,
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              !name.isEmpty, name != ".", name != "..", name.utf8.count <= 255,
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:\u{202a}\u{202b}\u{202c}\u{202d}\u{202e}\u{2066}\u{2067}\u{2068}\u{2069}")) == nil else {
            current = nil
            completionHandler(nil)
            message("Файл недоступен. Проверьте вход и имя файла.")
            return
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                   attributes: [.protectionKey: FileProtectionType.complete])
            let url = folder.appendingPathComponent(name, isDirectory: false)
            saved = url
            completionHandler(url)
        } catch {
            current = nil
            completionHandler(nil)
            message("Не удалось подготовить временную папку.")
        }
    }
    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard download === current else { return }
        current = nil
        discardFile()
        message("Загрузка прервалась. Проверьте сеть и свободное место.")
    }
    func downloadDidFinish(_ download: WKDownload) {
        guard download === current, let saved else { return }
        current = nil
        guard presentedViewController == nil else { discardFile(); return }
        let picker = UIDocumentPickerViewController(forExporting: [saved], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { discardFile() }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { discardFile() }
}
#endif
