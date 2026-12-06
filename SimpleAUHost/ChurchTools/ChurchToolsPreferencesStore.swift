import Foundation
import Security

enum ChurchToolsKeychainError: LocalizedError, Equatable {
    case readFailed(OSStatus)
    case saveFailed(OSStatus)
    case deleteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case let .readFailed(status):
            "Could not read ChurchTools token from Keychain (OSStatus \(status))."
        case let .saveFailed(status):
            "Could not save ChurchTools token to Keychain (OSStatus \(status))."
        case let .deleteFailed(status):
            "Could not remove ChurchTools token from Keychain (OSStatus \(status))."
        }
    }
}

protocol ChurchToolsTokenStorage {
    func loadToken() throws -> String
    func saveToken(_ token: String) throws
}

struct ChurchToolsKeychainStore: ChurchToolsTokenStorage {
    private let service: String
    private let account: String

    init(
        service: String = "dev.staubichsauger.SimpleAUHost.churchtools",
        account: String = "loginToken"
    ) {
        self.service = service
        self.account = account
    }

    func loadToken() throws -> String {
        let dataProtectionResult = copyMatching(useDataProtection: true)
        switch dataProtectionResult {
        case let .success(token):
            return token
        case .notFound:
            // Also check legacy keychain in case an older build saved there.
            switch copyMatching(useDataProtection: false) {
            case let .success(token):
                return token
            case .notFound:
                return ""
            case let .failure(status):
                throw ChurchToolsKeychainError.readFailed(status)
            }
        case let .failure(status) where status == errSecMissingEntitlement:
            switch copyMatching(useDataProtection: false) {
            case let .success(token):
                return token
            case .notFound:
                return ""
            case let .failure(fallbackStatus):
                throw ChurchToolsKeychainError.readFailed(fallbackStatus)
            }
        case let .failure(status):
            throw ChurchToolsKeychainError.readFailed(status)
        }
    }

    func saveToken(_ token: String) throws {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            try deleteToken()
            return
        }

        let dpStatus = upsert(data: data, useDataProtection: true)
        if dpStatus == errSecSuccess {
            return
        }
        if dpStatus == errSecMissingEntitlement {
            let legacyStatus = upsert(data: data, useDataProtection: false)
            guard legacyStatus == errSecSuccess else {
                throw ChurchToolsKeychainError.saveFailed(legacyStatus)
            }
            return
        }
        throw ChurchToolsKeychainError.saveFailed(dpStatus)
    }

    private enum CopyResult {
        case success(String)
        case notFound
        case failure(OSStatus)
    }

    private func baseQuery(useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if useDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    private func copyMatching(useDataProtection: Bool) -> CopyResult {
        var query = baseQuery(useDataProtection: useDataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess,
           let data = item as? Data,
           let token = String(data: data, encoding: .utf8) {
            return .success(token)
        }
        if status == errSecItemNotFound {
            return .notFound
        }
        return .failure(status)
    }

    private func upsert(data: Data, useDataProtection: Bool) -> OSStatus {
        let query = baseQuery(useDataProtection: useDataProtection)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(addQuery as CFDictionary, nil)
        }
        return updateStatus
    }

    private func deleteToken() throws {
        let dpStatus = SecItemDelete(baseQuery(useDataProtection: true) as CFDictionary)
        if dpStatus != errSecSuccess && dpStatus != errSecItemNotFound && dpStatus != errSecMissingEntitlement {
            throw ChurchToolsKeychainError.deleteFailed(dpStatus)
        }
        let legacyStatus = SecItemDelete(baseQuery(useDataProtection: false) as CFDictionary)
        if legacyStatus != errSecSuccess && legacyStatus != errSecItemNotFound {
            throw ChurchToolsKeychainError.deleteFailed(legacyStatus)
        }
    }
}

struct ChurchToolsPreferencesStore {
    private let userDefaults: UserDefaults
    private let tokenStorage: ChurchToolsTokenStorage

    init(
        userDefaults: UserDefaults,
        tokenStorage: ChurchToolsTokenStorage = ChurchToolsKeychainStore()
    ) {
        self.userDefaults = userDefaults
        self.tokenStorage = tokenStorage
    }

    func loadSettings() -> ChurchToolsSettings {
        let baseURL = userDefaults.string(forKey: Self.baseURLKey) ?? ""
        let calendarFilter = userDefaults.string(forKey: Self.calendarFilterKey) ?? ""
        let excludeTerms = userDefaults.string(forKey: Self.excludeTermsKey) ?? ChurchToolsSettings.defaultExcludeTermsText
        return ChurchToolsSettings(
            baseURLString: baseURL,
            calendarFilterText: calendarFilter,
            excludeTermsText: excludeTerms
        )
    }

    func persistSettings(_ settings: ChurchToolsSettings) {
        userDefaults.set(settings.baseURLString.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.baseURLKey)
        userDefaults.set(settings.calendarFilterText.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.calendarFilterKey)
        userDefaults.set(settings.excludeTermsText.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.excludeTermsKey)
    }

    func loadToken() throws -> String {
        try tokenStorage.loadToken()
    }

    func saveToken(_ token: String) throws {
        try tokenStorage.saveToken(token)
    }

    private static let baseURLKey = "churchTools.baseURL"
    private static let calendarFilterKey = "churchTools.calendarFilter"
    private static let excludeTermsKey = "churchTools.excludeTerms"
}
