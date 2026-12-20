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
