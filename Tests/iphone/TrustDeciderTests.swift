// SPDX-License-Identifier: GPL-3.0-only
// Pure deciders for the iPhone trusted flow (decision 8). The UI must call these.
//
// APIs required in MenuInvite.swift:
//   enum MenuHome { case connect, pair, session }
//   MenuTrust.shouldStore(welcomeTrust: String?, alreadySaved: Bool) -> Bool
//   MenuTrust.revokeOnEnd(current: String, trusted: String?) -> Bool
//   MenuTrust.home(hasTrusted: Bool, hasSession: Bool) -> MenuHome
//   MenuTrust.unreachableMessage, MenuTrust.forgottenMessage, MenuTrust.connectLabel (static let String)
import Foundation

extension TrustTests {
  static func deciders() {
    let origin = "https://pocketdive.ai"
    let key = encode(keyBytes(3))
    let other = encode(keyBytes(90))

    // shouldStore: only a valid key, only if nothing is saved yet this session.
    check("shouldStore: valid key, nothing saved", MenuTrust.shouldStore(welcomeTrust: key, alreadySaved: false))
    check("shouldStore: valid key, already saved", !MenuTrust.shouldStore(welcomeTrust: key, alreadySaved: true))
    check("shouldStore: no trust field", !MenuTrust.shouldStore(welcomeTrust: nil, alreadySaved: false))
    check("shouldStore: empty", !MenuTrust.shouldStore(welcomeTrust: "", alreadySaved: false))
    for (name, bad) in [
      ("short", String(key.dropLast())), ("long", key + "A"), ("padded", String(key.dropLast()) + "="),
      ("plus", String(key.dropLast()) + "+"), ("slash", String(key.dropLast()) + "/"),
      ("newline", key + "\n"), ("space", " " + key), ("link", origin + "/#pocket=" + key),
    ] {
      check("shouldStore: rejects \(name)", !MenuTrust.shouldStore(welcomeTrust: bad, alreadySaved: false))
    }

    // revokeOnEnd: End or Close never seals close=end into the trusted mailbox.
    let trustedLink = origin + "/#pocket=" + key
    let rotatingLink = origin + "/#pocket=" + other
    check("revokeOnEnd: current is the trusted invite", !MenuTrust.revokeOnEnd(current: trustedLink, trusted: trustedLink))
    check("revokeOnEnd: bare key equal to trusted", !MenuTrust.revokeOnEnd(current: key, trusted: key))
    check("revokeOnEnd: rotating invite still ends normally", MenuTrust.revokeOnEnd(current: rotatingLink, trusted: trustedLink))
    check("revokeOnEnd: nothing trusted", MenuTrust.revokeOnEnd(current: rotatingLink, trusted: nil))
    check("revokeOnEnd: nothing trusted, same text", MenuTrust.revokeOnEnd(current: trustedLink, trusted: nil))

    // home screen.
    check("home: trusted and idle", MenuTrust.home(hasTrusted: true, hasSession: false) == .connect)
    check("home: trusted with a session", MenuTrust.home(hasTrusted: true, hasSession: true) == .session)
    check("home: nothing trusted, idle", MenuTrust.home(hasTrusted: false, hasSession: false) == .pair)
    check("home: nothing trusted, session", MenuTrust.home(hasTrusted: false, hasSession: true) == .session)

    // copy, exactly as the spec words it, with no em or en dashes.
    check("hello keeps the same key through a delayed unlock",
      MenuTrust.savedHelloRetries * MenuTrust.helloRetryMilliseconds >= MenuTrust.wakeSeconds * 1000)
    check("late hello gets the host negotiation budget", MenuTrust.handshakeSeconds >= 25)
    check("copy: unreachable",
      MenuTrust.unreachableMessage
        == "Unlock your Mac and make sure Pairhop is open. Then tap Start session again.")
    check("copy: forgotten",
      MenuTrust.forgottenMessage == "This Mac forgot your iPhone. Scan a fresh QR to pair again.")
    check("copy: connect label", MenuTrust.connectLabel == "Start session")
    for (name, text) in [
      ("unreachable", MenuTrust.unreachableMessage), ("forgotten", MenuTrust.forgottenMessage),
      ("connect", MenuTrust.connectLabel),
    ] {
      check("copy: no dashes in \(name)", !text.contains("\u{2014}") && !text.contains("\u{2013}"))
    }
  }
}
