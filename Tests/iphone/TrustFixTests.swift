// SPDX-License-Identifier: GPL-3.0-only
// Regression tests for the review fixes: unprotected fallback, replace confirmation, copy.
import Foundation

extension TrustTests {
  static func fixes() {
    let origin = "https://pocketdive.ai"
    let trustedLink = origin + "/#pocket=" + encode(keyBytes(3))
    let rotatingLink = origin + "/#pocket=" + encode(keyBytes(90))

    // Finding 1: after approval the recovery key rotates, so End revokes the rotating mailbox
    // and never T. Before approval the recovery is still T.
    check("fix1: rotated recovery is revoked", MenuTrust.revokeOnEnd(current: rotatingLink, trusted: trustedLink))
    check("fix1: T itself is never revoked", !MenuTrust.revokeOnEnd(current: trustedLink, trusted: trustedLink))

    // Finding 3: only LAError.passcodeNotSet (-5) may fall back to an unprotected item.
    let la = "com.apple.LocalAuthentication"
    check("fix3: passcode not set may fall back", MenuTrust.mayStoreUnprotected(errorDomain: la, errorCode: -5))
    check("fix3: user cancel may not", !MenuTrust.mayStoreUnprotected(errorDomain: la, errorCode: -2))
    check("fix3: biometry unavailable may not", !MenuTrust.mayStoreUnprotected(errorDomain: la, errorCode: -6))
    check("fix3: no error info may not", !MenuTrust.mayStoreUnprotected(errorDomain: nil, errorCode: nil))
    check("fix3: -5 in another domain may not", !MenuTrust.mayStoreUnprotected(errorDomain: "NSOSStatusErrorDomain", errorCode: -5))

    // Finding 5: replacing a different trusted Mac needs a confirmation, the same Mac does not.
    check("fix5: nothing saved, no ask", !MenuTrust.needsReplaceConfirmation(savedID: nil, newID: "aa"))
    check("fix5: empty saved id, no ask", !MenuTrust.needsReplaceConfirmation(savedID: "", newID: "aa"))
    check("fix5: same Mac refreshes silently", !MenuTrust.needsReplaceConfirmation(savedID: "aa", newID: "aa"))
    check("fix5: different Mac asks", MenuTrust.needsReplaceConfirmation(savedID: "aa", newID: "bb"))

    // Replace is only valid on the original, live, code-approved connection.
    check("replace: same generation, live, first connection",
      MenuTrust.replaceStillValid(pendingGeneration: 2, currentGeneration: 2, closed: false, resumed: false))
    check("replace: invalid after a reconnect (generation moved)",
      !MenuTrust.replaceStillValid(pendingGeneration: 2, currentGeneration: 3, closed: false, resumed: false))
    check("replace: invalid once closed",
      !MenuTrust.replaceStillValid(pendingGeneration: 2, currentGeneration: 2, closed: true, resumed: false))
    check("replace: invalid on a resumed connection",
      !MenuTrust.replaceStillValid(pendingGeneration: 2, currentGeneration: 2, closed: false, resumed: true))
    check("replace copy: same Mac hint",
      MenuTrust.replaceMessage.hasPrefix("If this is the same Mac, tap Replace."))

    // Findings 4 and 6 copy.
    check("fix6: unsent copy",
      MenuTrust.forgetUnsentMessage == "Forgot it here. Your Mac didn't get the message, use Forget on the Mac too.")
    for (name, text) in [
      ("forgetUnsent", MenuTrust.forgetUnsentMessage), ("saveFailed", MenuTrust.saveFailedMessage),
      ("replaceTitle", MenuTrust.replaceTitle), ("replaceMessage", MenuTrust.replaceMessage),
    ] {
      check("fix copy: no dashes in \(name)", !text.contains("\u{2014}") && !text.contains("\u{2013}") && !text.isEmpty)
    }
  }
}

extension TrustTests {
  static func contract() {
    let description = MenuDescription(type: "answer", sdp: "v=0")
    func json(_ answer: MenuAnswer) -> [String: Any] {
      let data = (try? JSONEncoder().encode(answer)) ?? Data()
      return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    // Native declaration: only on the first join, never on a resume.
    let first = json(MenuAnswer(nonce: "n", answer: description, native: MenuTrust.nativeFlag(resuming: false), repeats: MenuTrust.repeatsFlag(resuming: false)))
    check("native: first join declares native true", first["native"] as? Bool == true)
    check("native: first join keeps nonce and answer",
      first["nonce"] as? String == "n" && (first["answer"] as? [String: String])?["type"] == "answer")
    let resume = json(MenuAnswer(nonce: "n", answer: description, native: MenuTrust.nativeFlag(resuming: true), repeats: MenuTrust.repeatsFlag(resuming: true)))
    check("native: resume omits the field", resume["native"] == nil)
    check("native: resume keeps nonce and answer", resume["nonce"] as? String == "n" && resume["answer"] != nil)
    // The Mac helper resends the trust welcome only when the answer says "repeats": true.
    check("repeats: first join sends repeats true", first["repeats"] as? Bool == true)
    check("repeats: resume omits the field", resume["repeats"] == nil)
    check("repeats: sent exactly when native is",
      (first["repeats"] != nil) == (first["native"] != nil) && (resume["repeats"] != nil) == (resume["native"] != nil))
    check("repeats: flag values", MenuTrust.repeatsFlag(resuming: false) == true && MenuTrust.repeatsFlag(resuming: true) == nil)
    check("native: flag values", MenuTrust.nativeFlag(resuming: false) == true && MenuTrust.nativeFlag(resuming: true) == nil)

    // When to confirm {"type":"trusted"}.
    check("trusted: carried, first, saved", MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: false, saved: true))
    check("trusted: not without trust in the welcome", !MenuTrust.shouldSendTrusted(welcomeCarriedTrust: false, resumed: false, saved: true))
    check("trusted: never on a resume", !MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: true, saved: true))
    check("trusted: not after a failed save or declined replace", !MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: false, saved: false))
  }
}
