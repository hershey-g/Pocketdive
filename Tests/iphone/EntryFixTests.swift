// SPDX-License-Identifier: GPL-3.0-only
// Regression tests for the code entry fix pass: deadline, auto submit, wrong code ordering, approval gate.
import Foundation

extension TrustTests {
  static func entryFix() {
    deadline()
    autoSubmit()
    endedReasons()
    gates()
  }

  private static func deadline() {
    check("deadline: plain connecting keeps the base", MenuCodeEntry.deadlineSeconds(stage: .connecting, base: 45) == 45)
    check("deadline: the field showing waits 100 s, not 45",
      MenuCodeEntry.deadlineSeconds(stage: .fieldShowing, base: 45) == 100)
    check("deadline: after the code went out it waits 100 s again",
      MenuCodeEntry.deadlineSeconds(stage: .codeSent, base: 45) == 100)
    check("deadline: matches the legacy verify wait", MenuTrust.digitWaitSeconds == 100)
    let fallback = "Your Mac didn\u{2019}t answer."
    check("deadline: connecting says the fallback", MenuCodeEntry.timeoutText(stage: .connecting, fallback: fallback) == fallback)
    for stage in [MenuCodeEntry.Stage.fieldShowing, .codeSent] {
      let said = MenuCodeEntry.timeoutText(stage: stage, fallback: fallback).replacingOccurrences(of: "\u{2019}", with: "'")
      check("deadline: entry stage message \(stage)",
        said == "Your Mac didn't confirm the code in time. Open the Pocketdive menu for a new code.")
      check("deadline: no dashes \(stage)", !said.contains("\u{2014}") && !said.contains("\u{2013}"))
    }
  }

  private static func autoSubmit() {
    let go = MenuCodeEntry.shouldAutoSubmit
    check("auto: the sixth typed digit submits", go("123-45", "123-456", false))
    check("auto: a paste into an empty field submits", go("", "123456", false))
    check("auto: a paste with a hyphen submits", go("", "123-456", false))
    check("auto: a paste with spaces submits", go("", " 123 456 ", false))
    check("auto: five digits do not", !go("123-4", "123-45", false))
    check("auto: nothing after the attempt went out", !go("", "123456", true))
    check("auto: no double submit when the text only reformats", !go("123456", "123-456", false))
    check("auto: clearing the field does not", !go("123-456", "", false))
    check("auto: ASCII digits only", !go("", "１２３４５６", false))
  }

  private static func endedReasons() {
    let wrong = MenuCodeEntry.wrongCode
    check("ended: host after the code, before approval", MenuCodeEntry.endedMessage(codeSent: true, approved: false, reason: "host") == wrong)
    check("ended: a dropped connection is not a wrong code",
      MenuCodeEntry.endedMessage(codeSent: true, approved: false, reason: "connection") == nil)
    check("ended: no reason is not a wrong code", MenuCodeEntry.endedMessage(codeSent: true, approved: false, reason: nil) == nil)
    check("ended: protocol is not a wrong code", MenuCodeEntry.endedMessage(codeSent: true, approved: false, reason: "protocol") == nil)
    check("ended: host without a code sent", MenuCodeEntry.endedMessage(codeSent: false, approved: false, reason: "host") == nil)
    check("ended: host after approval", MenuCodeEntry.endedMessage(codeSent: true, approved: true, reason: "host") == nil)
    // A dropped connection while the app was away goes through the existing lost message.
    check("ended: away and dropped says it was the app leaving",
      MenuPairingLifecycle.endedMessage(reason: "connection", pairing: .verifying, wasAway: true)
        == MenuPairingLifecycle.lostWhileAwayMessage)
  }

  private static func gates() {
    check("gate: approval from connecting is refused without a sent code",
      !MenuCodeEntry.acceptsApproval(from: .connecting, codeSent: false))
    check("gate: approval from connecting is accepted after the code went out",
      MenuCodeEntry.acceptsApproval(from: .connecting, codeSent: true))
    check("gate: legacy verify and reconnect do not need a code",
      MenuCodeEntry.acceptsApproval(from: .verify, codeSent: false) && MenuCodeEntry.acceptsApproval(from: .reconnecting, codeSent: false))
    check("field: a first join that is connecting",
      MenuCodeEntry.showsField(closed: false, resumed: false, hasRecovery: false, connecting: true))
    check("field: never on a resume", !MenuCodeEntry.showsField(closed: false, resumed: true, hasRecovery: false, connecting: true))
    check("field: never with a recovery key", !MenuCodeEntry.showsField(closed: false, resumed: false, hasRecovery: true, connecting: true))
    check("field: never once closed", !MenuCodeEntry.showsField(closed: true, resumed: false, hasRecovery: false, connecting: true))
    check("field: never outside connecting", !MenuCodeEntry.showsField(closed: false, resumed: false, hasRecovery: false, connecting: false))
    let plain = MenuCodeEntry.onVerify(declaredEntry: false)
    check("verify: a phone that did not declare entry discards nothing", plain.showDigits && !plain.discardTypedCode)
    let declared = MenuCodeEntry.onVerify(declaredEntry: true)
    check("verify: a phone that declared entry discards the typed code", declared.showDigits && declared.discardTypedCode)
    check("verify: the two handlings differ", plain != declared)
  }
}
