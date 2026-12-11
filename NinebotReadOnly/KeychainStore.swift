import Foundation
import Security

/// Stores the 16-byte pairing key in the iOS Keychain.
/// iOS does not expose the peripheral MAC address, so the account key is
/// the CBPeripheral identifier plus the advertised name.
enum KeychainStore {
    private static let service = "com.example.ninebotreadonly.pairing"

    static func account(peripheralID: UUID, advertisedName: String) -> String {
        "\(peripheralID.uuidString)|\(advertisedName)"
    }

    static func save(key: Data, peripheralID: UUID, advertisedName: String) throws {
        let account = account(peripheralID: peripheralID, advertisedName: advertisedName)
        delete(peripheralID: peripheralID, advertisedName: advertisedName)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.status(status)
        }
    }

    static func load(peripheralID: UUID, advertisedName: String) -> Data? {
        let account = account(peripheralID: peripheralID, advertisedName: advertisedName)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, data.count == 16 else {
            return nil
        }
        return data
    }

    static func delete(peripheralID: UUID, advertisedName: String) {
        let account = account(peripheralID: peripheralID, advertisedName: advertisedName)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum KeychainError: Error, LocalizedError {
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .status(let status):
                return "Keychain 保存失败，OSStatus=\(status)"
            }
        }
    }
}
