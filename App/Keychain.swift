import Foundation
import Security

/// All secrets live in ONE Keychain item (a JSON map of account → value). Keychain items are tied to the code
/// signature of the app that created them, and this app is ad-hoc signed, so every update is a "new" app that
/// macOS asks about once per item: with a single item that is one prompt per update instead of one per secret.
/// Older builds stored one item per secret; the first read migrates those into the blob and deletes them.
enum Keychain {
    nonisolated(unsafe) static var service = "com.karharry.homelabmanagement"
    private static let blobAccount = "secrets.v1"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: String]?

    static func get(_ account: String) -> String {
        lock.lock(); defer { lock.unlock() }
        if let map = load() { return map[account] ?? "" }
        return legacyGet(account) ?? ""   // blob unreadable (migration declined): keep using the old item
    }

    static func set(_ value: String, for account: String) {
        lock.lock(); defer { lock.unlock() }
        // If the blob couldn't be read (access denied), don't overwrite it with a partial map.
        guard var map = load() else { legacySet(value, account); return }
        if value.isEmpty { map[account] = nil } else { map[account] = value }
        if save(map) { cache = map }
    }

    static func remove(_ account: String) { set("", for: account) }

    /// Forgets the in-memory copy so the next call reads the Keychain again (tests).
    static func resetCache() { lock.lock(); cache = nil; lock.unlock() }

    // MARK: Storage (callers hold `lock`)

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// nil = the Keychain refused (e.g. the user clicked Deny); an empty map = nothing stored yet.
    private static func load() -> [String: String]? {
        if let cache { return cache }
        var q = query(blobAccount)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess:
            let map = ((out as? Data).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }) ?? [:]
            cache = map
            return map
        case errSecItemNotFound:
            guard let map = migrateLegacyItems() else { return nil }   // denied/cancelled: don't cache an empty map
            cache = map
            return map
        default:
            return nil
        }
    }

    private static func save(_ map: [String: String]) -> Bool {
        guard let data = try? JSONEncoder().encode(map) else { return false }
        let status = SecItemUpdate(query(blobAccount) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var add = query(blobAccount)
        add[kSecValueData as String] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    /// Moves the per-secret items older builds created into the blob, then deletes them. Items are only deleted
    /// once the blob has been written, so a failure leaves them where they were.
    private static func migrateLegacyItems() -> [String: String]? {
        // macOS refuses kSecReturnData together with kSecMatchLimitAll, so list the accounts first, then read each one.
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitAll]
        var out: AnyObject?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: break
        case errSecItemNotFound: return [:]
        default: return nil
        }
        guard let rows = out as? [[String: Any]] else { return nil }
        var map: [String: String] = [:]
        for r in rows {
            guard let account = r[kSecAttrAccount as String] as? String, account != blobAccount else { continue }
            guard let v = legacyGet(account) else { return nil }   // denied/cancelled: leave every old item as it is
            map[account] = v
        }
        guard !map.isEmpty else { return [:] }
        guard save(map) else { return map }
        // Only delete the old items once the blob reads back identically.
        var check = query(blobAccount)
        check[kSecReturnData as String] = true
        var back: AnyObject?
        guard SecItemCopyMatching(check as CFDictionary, &back) == errSecSuccess,
              let d = back as? Data, (try? JSONDecoder().decode([String: String].self, from: d)) == map else { return map }
        for account in map.keys { SecItemDelete(query(account) as CFDictionary) }
        return map
    }

    private static func legacyGet(_ account: String) -> String? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return (out as? Data).map { String(decoding: $0, as: UTF8.self) } ?? ""
        case errSecItemNotFound: return ""
        default: return nil
        }
    }

    private static func legacySet(_ value: String, _ account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query(account)
        add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}
