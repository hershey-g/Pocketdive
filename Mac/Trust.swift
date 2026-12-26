// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import Security

/// Where the trust key T lives on the Mac. One trusted iPhone at a time.
/// Not main-actor bound so a test can swap in memory.
protocol TrustStore: AnyObject {
  func load() -> String?
  func save(_ trust: String)
  /// Deletes the key. True only when it is really gone (or was never there).
  /// A false answer means the key may still be stored and must not look forgotten.
  func clear() -> Bool
}

/// The login Keychain. T is never logged, shown or written anywhere else.
/// Nothing is read until something asks, and a read is remembered in memory.
final class KeychainTrustStore: TrustStore {
  static let service = "local.pocketdive.mac.trust"
  static let account = "iphone"
  private let lock = NSLock()
  private var loaded = false
  private var cached: String?

  private var match: [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: Self.service,
      kSecAttrAccount as String: Self.account,
    ]
  }

  func load() -> String? {
    lock.lock()
    defer { lock.unlock() }
    if loaded { return cached }
    var query = match
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &out)
    if status == errSecSuccess, let data = out as? Data, let key = String(data: data, encoding: .utf8),
      key.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil
    {
      cached = key
      loaded = true
    } else if status == errSecItemNotFound {
      cached = nil
      loaded = true
    } else {
      // Locked or unreadable: treat as none for now and ask again next time.
      return nil
    }
    return cached
  }

  func save(_ trust: String) {
    lock.lock()
    defer { lock.unlock() }
    // Update in place, or add when nothing is there. Never delete first: a
    // failed write must not lose the key that already works.
    let fields: [String: Any] = [
      kSecValueData as String: Data(trust.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    var status = SecItemUpdate(match as CFDictionary, fields as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(match.merging(fields) { $1 } as CFDictionary, nil)
    }
    if status == errSecSuccess {
      cached = trust
      loaded = true
    } else {
      // The old key, if any, is still stored. Read it again next time.
      loaded = false
    }
  }

  /// Only a deleted item or no item at all means the key is gone. Anything else
  /// (a locked Keychain, a denied prompt) leaves it stored.
  static func deleteSucceeded(_ status: OSStatus) -> Bool {
    status == errSecSuccess || status == errSecItemNotFound
  }

  @discardableResult func clear() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let status = SecItemDelete(match as CFDictionary)
    guard Self.deleteSucceeded(status) else {
      // Still stored, as far as we know. Read it again next time.
      loaded = false
      return false
    }
    cached = nil
    loaded = true
    return true
  }
}

extension Model {
  /// This Mac's display name, read once, for the helper's POCKETDIVE_NAME.
  static let macName = DeviceName.thisMac()

  /// A fresh trust key: 32 random bytes, base64url without padding (43 characters), like a pocket key.
  static func makeTrustKey() -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      // Never fall back to a weak key. A fresh pairing simply won't be trusted.
      return ""
    }
    return Data(bytes).base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// The one line that carries T to the helper. Only ever written to its stdin.
  static func trustLine(_ trust: String) -> Data { Data(("trust " + trust + "\n").utf8) }

  /// One way digest that binds a remembered pointer approval to one trust key.
  static func pointerDigest(_ trust: String) -> String {
    SHA256.hash(data: Data(("pairhop-remember-pointer " + trust).utf8))
      .map { String(format: "%02x", $0) }.joined()
  }

  /// A digest of a wake the helper accepted: 64 lowercase hex characters.
  static func validDigest(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}
