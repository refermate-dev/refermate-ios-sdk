import Foundation
import Security

public enum RefermateStorageReadResult: Equatable, Sendable {
    case found(String)
    case notFound
    case unavailable
}

public protocol RefermateAttributionStorage: Sendable {
    func read() -> RefermateStorageReadResult
    @discardableResult
    func write(_ value: String) -> Bool
    @discardableResult
    func remove() -> Bool
}

public protocol RefermateInstallTimeProvider: Sendable {
    func currentInstallTimeMs() -> Int64?
}

/// Keychain storage for attribution state. Uses `SecItemUpdate` falling back
/// to `SecItemAdd` on `errSecItemNotFound`, with
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` and
/// `kSecAttrSynchronizable: kCFBooleanFalse`. Treats pre-unlock
/// `errSecInteractionNotAllowed` as `.unavailable` (recoverable) rather than
/// `.notFound` so state is never wiped before first unlock.
public final class KeychainAttributionStorage: RefermateAttributionStorage, @unchecked Sendable {
    private let service: String
    private let account: String

    public init(
        service: String = "com.refermate.attribution",
        account: String = "refermate_attribution_state_v1"
    ) {
        self.service = service
        self.account = account
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    public func read() -> RefermateStorageReadResult {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return .notFound
        }
        if status == errSecSuccess, let data = result as? Data,
           let value = String(data: data, encoding: .utf8)
        {
            return .found(value)
        }
        return .unavailable
    }

    @discardableResult
    public func write(_ value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let query = baseQuery()
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                return SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary) == errSecSuccess
            }
            return addStatus == errSecSuccess
        }
        return false
    }

    @discardableResult
    public func remove() -> Bool {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// UserDefaults-backed sentinel storage that is wiped on app uninstall (unlike Keychain),
/// allowing clean reinstall detection. Privacy manifest declares `CA92.1`.
public final class UserDefaultsInstallSentinelStorage: RefermateAttributionStorage, @unchecked Sendable {
    private let suiteName: String?
    private let key: String

    public init(suiteName: String? = nil, key: String = "refermate_attribution_install_sentinel_v1") {
        self.suiteName = suiteName
        self.key = key
    }

    private func defaults() -> UserDefaults? {
        if let suiteName {
            return UserDefaults(suiteName: suiteName)
        }
        return UserDefaults.standard
    }

    public func read() -> RefermateStorageReadResult {
        guard let defaults = defaults() else { return .unavailable }
        guard let value = defaults.string(forKey: key) else { return .notFound }
        return .found(value)
    }

    @discardableResult
    public func write(_ value: String) -> Bool {
        guard let defaults = defaults() else { return false }
        defaults.set(value, forKey: key)
        return true
    }

    @discardableResult
    public func remove() -> Bool {
        guard let defaults = defaults() else { return false }
        defaults.removeObject(forKey: key)
        return true
    }
}

/// Reads the app container's `.documentDirectory` creation date as install timestamp.
/// Privacy manifest declares `NSPrivacyAccessedAPICategoryFileTimestamp` reason `C617.1`.
public struct DocumentDirectoryInstallTimeProvider: RefermateInstallTimeProvider {
    public init() {}

    public func currentInstallTimeMs() -> Int64? {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let creationDate = attrs[.creationDate] as? Date
        else {
            return nil
        }
        let ms = creationDate.timeIntervalSince1970 * 1000.0
        guard ms.isFinite && ms > 0 else { return nil }
        return Int64(ms)
    }
}

/// Thread-safe in-memory storage for tests and custom integrations.
public final class InMemoryAttributionStorage: RefermateAttributionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    private var _unavailable: Bool = false

    public var unavailable: Bool {
        get { lock.withLock { _unavailable } }
        set { lock.withLock { _unavailable = newValue } }
    }

    public init(initial: String? = nil) {
        self.stored = initial
    }

    public func read() -> RefermateStorageReadResult {
        lock.withLock {
            if _unavailable { return .unavailable }
            guard let stored else { return .notFound }
            return .found(stored)
        }
    }

    @discardableResult
    public func write(_ value: String) -> Bool {
        lock.withLock {
            if _unavailable { return false }
            stored = value
            return true
        }
    }

    @discardableResult
    public func remove() -> Bool {
        lock.withLock {
            if _unavailable { return false }
            stored = nil
            return true
        }
    }
}
