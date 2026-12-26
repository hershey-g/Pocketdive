// SPDX-License-Identifier: GPL-3.0-only
// Acceptance tests for the iPhone side of "Trusted iPhone pairing".
// Compiled standalone on macOS: swiftc -parse-as-library MenuInvite.swift Tests/iphone/*.swift
// Bundle.main has no PocketdiveSite here, so https://pocketdive.ai is the only allowed origin.
//
// API required in MenuInvite.swift:
//   enum MenuTrust { static func invite(trust: String, origin: String) -> MenuInvite? }
import CryptoKit
import Foundation

@main
struct TrustTests {
  static var failures = 0

  static func check(_ name: String, _ ok: Bool) {
    if ok {
      print("PASS: \(name)")
    } else {
      print("FAIL: \(name)")
      failures += 1
    }
  }

  static func keyBytes(_ seed: UInt8) -> Data { Data((0..<32).map { seed &+ UInt8($0) }) }

  static func encode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  static func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func main() {
    let origin = "https://pocketdive.ai"
    let raw = keyBytes(1)
    let trust = encode(raw)
    check("test key is 43 chars", trust.count == 43)

    // Valid key and allowed origin.
    if let invite = MenuTrust.invite(trust: trust, origin: origin) {
      check("valid: link is origin + #pocket= + T", invite.link == origin + "/#pocket=" + trust)
      check("valid: id is sha256(T) hex", invite.id == sha256Hex(raw))
      check("valid: origin kept", invite.origin == origin)
      check("valid: endpoint is the pairing api", invite.endpoint.absoluteString == origin + "/api/pair")
      // The stored link must parse back to the same room later (what the Keychain item holds).
      let again = MenuInvite(invite.link)
      check("valid: stored link round trips", again?.id == invite.id && again?.origin == origin)
      // It must derive the same mailbox the Mac helper polls: roomForKey(origin, T).id = sha256(T).
      let pairing = MenuInvite(origin + "/#pocket=" + encode(keyBytes(77)))
      check("valid: differs from another invite", pairing != nil && pairing?.id != invite.id)
    } else {
      check("valid: invite built", false)
    }

    // Known vector: 43 x "A" is 32 zero bytes.
    let zeros = MenuTrust.invite(trust: String(repeating: "A", count: 43), origin: origin)
    check(
      "known vector sha256 of 32 zero bytes",
      zeros?.id == "66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925")

    // URL-safe alphabet characters are fine.
    let dashUnderscore = encode(Data([0xfb, 0xff, 0xbe] + Array(repeating: UInt8(0xfb), count: 29)))
    check(
      "url-safe characters accepted",
      (dashUnderscore.contains("-") || dashUnderscore.contains("_"))
        && MenuTrust.invite(trust: dashUnderscore, origin: origin) != nil)

    // Bad keys.
    let bad: [(String, String)] = [
      ("empty key", ""),
      ("42 chars", String(trust.dropLast())),
      ("44 chars", trust + "A"),
      ("padded", String(trust.dropLast()) + "="),
      ("double padded", String(trust.dropFirst(2)) + "=="),
      ("plus", String(trust.dropLast()) + "+"),
      ("slash", String(trust.dropLast()) + "/"),
      ("space inside", String(trust.prefix(10)) + " " + String(trust.dropFirst(11))),
      ("leading space", " " + trust),
      ("trailing newline", trust + "\n"),
      ("leading newline", "\n" + trust),
      ("trailing space", trust + " "),
      ("fragment injection", trust + "&x=1"),
      ("query injection", String(trust.prefix(30)) + "?x=1" + String(trust.suffix(9))),
      ("non ascii", String(trust.dropLast()) + "é"),
      ("a whole link", origin + "/#pocket=" + trust),
    ]
    for (name, key) in bad {
      check("rejects \(name)", MenuTrust.invite(trust: key, origin: origin) == nil)
    }

    // Bad origins.
    let origins: [(String, String)] = [
      ("foreign origin", "https://evil.example"),
      ("http origin", "http://pocketdive.ai"),
      ("lookalike suffix", "https://pocketdive.ai.evil.example"),
      ("lookalike prefix", "https://evilpocketdive.ai"),
      ("subdomain", "https://www.pocketdive.ai"),
      ("custom port", "https://pocketdive.ai:8443"),
      ("origin with path", "https://pocketdive.ai/x"),
      ("origin with query", "https://pocketdive.ai?x=1"),
      ("origin with fragment", "https://pocketdive.ai/#pocket=" + trust),
      ("userinfo", "https://user@pocketdive.ai"),
      ("userinfo lookalike", "https://pocketdive.ai@evil.example"),
      ("loopback http", "http://127.0.0.1:5173"),
      ("no scheme", "pocketdive.ai"),
      ("empty origin", ""),
      ("file scheme", "file:///etc/passwd"),
    ]
    for (name, bad) in origins {
      check("rejects \(name)", MenuTrust.invite(trust: trust, origin: bad) == nil)
    }

    // The trusted invite always uses the pairing invite's own origin, never a different one.
    if let pairing = MenuInvite(origin + "/#pocket=" + encode(keyBytes(50))),
      let trusted = MenuTrust.invite(trust: trust, origin: pairing.origin)
    {
      check("pairing origin reused for trusted invite", trusted.origin == pairing.origin)
    } else {
      check("pairing origin reused for trusted invite", false)
    }

    deciders()
    fixes()
    contract()
    followups()
    background()
    backgroundFixes()
    backgroundWinddown()
    switchGrace()
    entry()
    entryFix()
    pairedCard()

    if failures > 0 {
      print("\(failures) failure(s)")
      exit(1)
    }
    print("PASS: all trusted iPhone tests")
  }
}
