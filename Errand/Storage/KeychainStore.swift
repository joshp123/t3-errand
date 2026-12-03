import Foundation
import Security

struct ServerCredentials: Codable, Equatable, Sendable {
    let environmentId: String
    let baseURL: URL
    let bearerToken: String
    let environmentLabel: String
    let expiresAt: Date?

    init(
        environmentId: String,
        baseURL: URL,
        bearerToken: String,
        environmentLabel: String,
        expiresAt: Date?
    ) {
        self.environmentId = environmentId
        self.baseURL = baseURL
        self.bearerToken = bearerToken
        self.environmentLabel = environmentLabel
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.environmentId = try c.decodeIfPresent(String.self, forKey: .environmentId) ?? ""
        self.baseURL = try c.decode(URL.self, forKey: .baseURL)
        self.bearerToken = try c.decode(String.self, forKey: .bearerToken)
        self.environmentLabel = try c.decode(String.self, forKey: .environmentLabel)
        self.expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
    }
}

enum KeychainError: Error, LocalizedError {
    case operationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .operationFailed(let status):
            return "Keychain error (OSStatus \(status))."
        }
    }
}

enum KeychainStore {
    private static let service = "dev.errand.ios.t3-credentials"
    private static let account = "primary-server"

    static func load() -> ServerCredentials? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ServerCredentials.self, from: data)
    }

    static func save(_ credentials: ServerCredentials) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(credentials)

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        // Delete before add so upgrading accessibility class never fails with errSecParam
        let deleteStatus = SecItemDelete(baseQuery as CFDictionary)
        if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
            throw KeychainError.operationFailed(deleteStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.operationFailed(addStatus)
        }
    }

    static func clear() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.operationFailed(status)
        }
    }
}
