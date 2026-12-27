import Foundation
import Security

public protocol CredentialStore: Sendable {
    func setPassword(_ password: String?, forKey key: String) throws
    func password(forKey key: String) throws -> String?
    func deletePassword(forKey key: String) throws
}

public struct KeychainCredentialStore: CredentialStore {
    public let service: String

    public init(service: String = "com.ionutale.DiskShelf") {
        self.service = service
    }

    public func setPassword(_ password: String?, forKey key: String) throws {
        guard let password, !password.isEmpty else {
            try deletePassword(forKey: key)
            return
        }
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw DiskShelfError.keychain(errorMessage(addStatus))
            }
        } else if updateStatus != errSecSuccess {
            throw DiskShelfError.keychain(errorMessage(updateStatus))
        }
    }

    public func password(forKey key: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw DiskShelfError.keychain(errorMessage(status)) }
        guard let data = item as? Data, let string = String(data: data, encoding: .utf8) else {
            throw DiskShelfError.keychain("Stored password is not valid UTF-8")
        }
        return string
    }

    public func deletePassword(forKey key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw DiskShelfError.keychain(errorMessage(status))
        }
    }

    private func errorMessage(_ status: OSStatus) -> String {
        if let message = SecCopyErrorMessageString(status, nil) as String? {
            return "\(message) (\(status))"
        }
        return "OSStatus \(status)"
    }
}

public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]

    public init() {}

    public func setPassword(_ password: String?, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let password, !password.isEmpty {
            storage[key] = password
        } else {
            storage.removeValue(forKey: key)
        }
    }

    public func password(forKey key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func deletePassword(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}
