import Foundation
import Security

struct H2TAdminCredentials: Codable {
    let server: String
    let apiKey: String
    var controlURL: String? = nil
}

// Administrator credentials are separate from both VPN identity and signing.
// No UserDefaults, file, iCloud, or backup fallback is used for the secret.
struct H2TAdminCredentialVault {
    private let service = (Bundle.main.bundleIdentifier ?? "dev.headtotail.ios") + ".headscale-admin"
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: "administrator",
         kSecAttrSynchronizable as String: false]
    }
    private func failure(_ status: OSStatus) -> H2TAdminAPIError {
        H2TAdminAPIError(message: "Не удалось открыть ключ администратора: " +
            ((SecCopyErrorMessageString(status, nil) as String?) ?? "Ошибка связки ключей \(status)."))
    }
    func load() throws -> H2TAdminCredentials? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw failure(status) }
        guard let data = result as? Data else { throw H2TAdminAPIError(message: "Не удалось прочитать ключ администратора.") }
        return try JSONDecoder().decode(H2TAdminCredentials.self, from: data)
    }
    func save(_ credentials: H2TAdminCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        #if os(macOS)
        let attributes: [String: Any] = [kSecValueData as String: data]
        #else
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        #endif
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw failure(updated) }
        var item = query
        for (key, value) in attributes { item[key] = value }
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw failure(added) }
    }
    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw failure(status) }
    }
}
