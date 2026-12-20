// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

struct MenuInvite {
  let endpoint: URL
  let origin: String
  let link: String
  let id: String
  private let key: SymmetricKey

  init?(_ text: String) {
    guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.user == nil, url.password == nil, url.query == nil, url.path == "/",
      let fragment = url.percentEncodedFragment,
      fragment.hasPrefix("pocket="),
      let raw = Self.decodeKey(String(fragment.dropFirst(7)))
    else { return nil }

    let production = url.scheme == "https" && url.port == nil && Self.sites.contains(url.host ?? "")
    #if DEBUG
      let loopback = url.scheme == "http" && url.host == "127.0.0.1" && url.port == 5173
    #else
      let loopback = false
    #endif
    guard production || loopback else { return nil }

    var api = url
    api.fragment = nil
    api.path = ""
    guard let origin = api.string else { return nil }
    api.path = "/api/pair"
    guard let endpoint = api.url else { return nil }
    self.endpoint = endpoint
    self.origin = origin
    link = origin + "/#" + fragment
    id = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    key = SymmetricKey(data: raw)
  }

  func rekey(_ secret: String) -> MenuInvite? {
    MenuInvite(origin + "/#pocket=" + secret)
  }

  static func freshKey() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// pocketdive.ai, plus the host of a fork's own pairing site (PocketdiveSite in Info.plist).
  static let sites: Set<String> = {
    var hosts: Set<String> = ["pocketdive.ai"]
    if let value = Bundle.main.object(forInfoDictionaryKey: "PocketdiveSite") as? String,
      !value.contains("?"), !value.contains("#"), !value.contains("%"), !value.contains("["),
      let u = URLComponents(string: value), u.scheme == "https", u.port == nil,
      u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/",
      let host = u.host, host.contains("."), host == host.lowercased()
    {
      hosts.insert(host)
    }
    return hosts
  }()

  private static func decodeKey(_ value: String) -> Data? {
    guard value.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
      let bytes = Data(base64Encoded: value.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/") + "="),
      bytes.count == 32
    else { return nil }
    return bytes
  }

  func seal<T: Encodable>(_ slot: String, _ value: T) throws -> String {
    let plain = try JSONEncoder().encode(value)
    let sealed = try AES.GCM.seal(plain, using: key, authenticating: Data(slot.utf8))
    guard let box = sealed.combined else { throw MenuPairError.invalid }
    return box.base64EncodedString()
  }

  func open<T: Decodable>(_ slot: String, _ value: String, as type: T.Type) throws -> T {
    guard let data = Data(base64Encoded: value) else { throw MenuPairError.invalid }
    let sealed = try AES.GCM.SealedBox(combined: data)
    let plain = try AES.GCM.open(sealed, using: key, authenticating: Data(slot.utf8))
    return try JSONDecoder().decode(type, from: plain)
  }
}

enum MenuPairError: LocalizedError {
  case expired, used, unavailable, invalid, ended

  var errorDescription: String? {
    switch self {
    case .ended: "The Mac ended this session. Scan a fresh QR to reconnect."
    case .expired: "This code expired. Open the Pocketdive menu and scan a fresh QR."
    case .used: "This code is already in use. Open the Pocketdive menu and scan a fresh QR."
    case .unavailable: "Pairing is unavailable. Check your connection and try again."
    case .invalid: "Could not verify the Mac. Open the Pocketdive menu and scan a fresh QR."
    }
  }
}
