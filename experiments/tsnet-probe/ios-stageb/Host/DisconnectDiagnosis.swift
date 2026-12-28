import Foundation
import NetworkExtension

/// Stop reasons are explicit signals from the provider. A missing reason
/// (e.g. termination without stopTunnel) permits observations, not a cause.
struct ZDisconnectDiagnosis {
    let date: Date
    let title: String
    let advice: String
    let code: String

    static func diagnose(_ record: ZTunnelStop?, observed: Bool, startup: Bool, warning: Bool,
                         extensionMissing: Bool, invalid: Bool, errorCode: Int?, now: Date = Date()) -> Self? {
        let stop = record.flatMap { $0.recent(at: now, window: observed ? 90 : 86400) ? $0 : nil }
        guard observed || stop != nil || invalid || startup || errorCode != nil else { return nil }
        let code = [stop.map { "iOS · \($0.reason)" }, errorCode.map { "VPN · \($0)" }]
            .compactMap { $0 }.joined(separator: "  ·  ")
        func result(_ title: String, _ advice: String) -> Self {
            Self(date: stop?.date ?? now, title: title, advice: advice, code: code)
        }
        if let stop, let reason = NEProviderStopReason(rawValue: stop.reason) {
            switch reason {
            case .userInitiated: return nil
            case .noNetworkAvailable:
                return result("Нет подключения к сети", "Проверьте Wi-Fi или мобильные данные и повторите подключение.")
            case .unrecoverableNetworkChange:
                return result("Сеть изменилась во время работы VPN", "Дождитесь устойчивого сигнала и заново включите VPN.")
            case .authenticationCanceled:
                return result("Вход прерван", "Повторите вход и проверьте регистрацию устройства в Headscale.")
            case .configurationFailed, .configurationDisabled, .configurationRemoved, .providerDisabled:
                return result("Профиль VPN отключён или недоступен", "Проверьте профиль в настройках iOS и разрешение Packet Tunnel.")
            case .superceded:
                return result("Другой профиль получил приоритет", "Проверьте активные VPN и правила автоподключения.")
            case .providerFailed, .internalError:
                return result("Сбой расширения VPN", "Повторите запуск. Если сбой повторится, проверьте подпись PacketTunnel и журнал системы.")
            case .connectionFailed:
                return result("Не удалось установить соединение", "Проверьте интернет, доступность Headscale и регистрацию устройства.")
            case .sleep, .idleTimeout:
                return result("iOS приостановила VPN при простое", "Проверьте настройку автоподключения.")
            case .appUpdate:
                return result("Обновление приложения", "Завершите обновление и снова включите VPN.")
            default: break
            }
        }
        if invalid { return result("Ошибка конфигурации", "Проверьте системный профиль VPN и подпись приложения.") }
        if startup { return result("Запуск VPN прерван", "Проверьте параметры Headscale и доступность сервера.") }
        if extensionMissing { return result("Расширение перестало отвечать", "Причина не установлена. Проверьте запуск VPN и свободную память.") }
        if warning || stop?.warning == true {
            return result("До отключения были сбои сети", "Проверьте подключение к интернету и доступность выбранного узла выхода.")
        }
        return result("Причина отключения неизвестна", "Проверьте подключение к интернету и другие VPN на устройстве.")
    }
}
