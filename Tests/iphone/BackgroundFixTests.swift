// SPDX-License-Identifier: GPL-3.0-only
// Regression tests for the fix pass on "Pairing survives leaving the iPhone app".
import Foundation

extension TrustTests {
  static func backgroundFixes() {
    endedMessages()
    pairingChanges()
    holdEdgeCases()
  }

  private static func endedMessages() {
    let lost = MenuPairingLifecycle.lostWhileAwayMessage
    let denied = MenuPairingLifecycle.didntApproveMessage
    check("ended: the existing not-approved text is unchanged",
      denied == "The Mac didn’t approve this session. Scan a fresh QR and check the six digits.")
    check("ended: digits shown, away, connection dropped says it was closed",
      MenuPairingLifecycle.endedMessage(reason: "connection", pairing: .verifying, wasAway: true) == lost)
    check("ended: digits shown, away, unknown reason says it was closed",
      MenuPairingLifecycle.endedMessage(reason: nil, pairing: .verifying, wasAway: true) == lost)
    check("ended: digits shown, never away, keeps the not-approved text",
      MenuPairingLifecycle.endedMessage(reason: "connection", pairing: .verifying, wasAway: false) == denied)
    check("ended: the Mac's own end keeps the not-approved text, even when away",
      MenuPairingLifecycle.endedMessage(reason: "host", pairing: .verifying, wasAway: true) == denied)
    check("ended: the Mac's own end keeps the not-approved text in the foreground",
      MenuPairingLifecycle.endedMessage(reason: "host", pairing: .verifying, wasAway: false) == denied)
    for phase in [MenuPairingPhase.idle, .connecting, .approved, .failed] {
      check("ended \(phase): not showing digits, the caller keeps its own handling",
        MenuPairingLifecycle.endedMessage(reason: "connection", pairing: phase, wasAway: true) == nil)
    }
    check("ended: the away message never says expired",
      !(MenuPairingLifecycle.endedMessage(reason: "connection", pairing: .verifying, wasAway: true) ?? "")
        .lowercased().contains("expired"))
  }

  private static func pairingChanges() {
    for to in [MenuPairingPhase.approved, .failed, .idle] {
      for from in [MenuPairingPhase.connecting, .verifying] {
        let plan = MenuPairingLifecycle.onPairingChange(scene: .background, from: from, to: to)
        check("change background \(from)->\(to): close and suspend like today",
          plan?.closeLink == true && plan?.suspendViewer == true && plan?.holdBackgroundTask == false)
      }
    }
    check("change: connecting to verifying in the background changes nothing",
      MenuPairingLifecycle.onPairingChange(scene: .background, from: .connecting, to: .verifying) == nil)
    check("change: repeats change nothing",
      MenuPairingLifecycle.onPairingChange(scene: .background, from: .verifying, to: .verifying) == nil)
    for scene in [MenuScene.active, .inactive] {
      check("change \(scene): approval is not acted on",
        MenuPairingLifecycle.onPairingChange(scene: scene, from: .verifying, to: .approved) == nil)
    }
    check("change: an approved session going idle is not a pairing change",
      MenuPairingLifecycle.onPairingChange(scene: .background, from: .approved, to: .idle) == nil)
    check("change: starting a pairing in the background changes nothing",
      MenuPairingLifecycle.onPairingChange(scene: .background, from: .idle, to: .connecting) == nil)
  }

  private final class Box {
    var begun = 0
    var ended: [Int] = []
    var expiries: [() -> Void] = []
  }

  private static func holdEdgeCases() {
    // The system expires the task before begin returns its token: the token is ended once, when known.
    do {
      let b = Box()
      var hold: MenuBackgroundHold!
      hold = MenuBackgroundHold(
        begin: { onExpiry in
          b.begun += 1
          b.expiries.append(onExpiry)
          onExpiry()  // fires before the token is returned
          return 200 + b.begun
        },
        end: { b.ended.append($0) })
      hold.pairing(.connecting)
      check("hold early expiry: the token is ended once it is known", b.ended == [201])
      check("hold early expiry: not holding afterwards", !hold.isHolding)
      b.expiries.first?()
      hold.pairing(.verifying)
      hold.pairing(.failed)
      check("hold early expiry: nothing ends twice", b.ended == [201])
      hold.pairing(.idle)
      hold.pairing(.connecting)
      check("hold early expiry: a new pairing begins a new task", b.begun == 2 && b.ended == [201, 202])
      _ = hold
    }

    // An early expiry of an older task does not end a newer one.
    do {
      let b = Box()
      let hold = MenuBackgroundHold(
        begin: { onExpiry in b.begun += 1; b.expiries.append(onExpiry); return 300 + b.begun },
        end: { b.ended.append($0) })
      hold.pairing(.connecting)
      hold.pairing(.failed)
      hold.pairing(.connecting)
      b.expiries.first?()
      check("hold: an old expiry does not end the new task", b.ended == [301] && hold.isHolding)
    }

    // Dropping the hold while it holds ends the task; an ended hold ends nothing more.
    do {
      let b = Box()
      var hold: MenuBackgroundHold? = MenuBackgroundHold(
        begin: { onExpiry in b.begun += 1; b.expiries.append(onExpiry); return 400 + b.begun },
        end: { b.ended.append($0) })
      hold?.pairing(.verifying)
      hold = nil
      check("hold deinit: ends a held task", b.ended == [401])
      b.expiries.first?()
      check("hold deinit: a late expiry after release does nothing", b.ended == [401])
    }
    do {
      let b = Box()
      var hold: MenuBackgroundHold? = MenuBackgroundHold(
        begin: { _ in b.begun += 1; return 500 + b.begun }, end: { b.ended.append($0) })
      hold?.pairing(.connecting)
      hold?.pairing(.approved)
      hold = nil
      check("hold deinit: an already ended task is not ended again", b.ended == [501])
    }
    do {
      let b = Box()
      var hold: MenuBackgroundHold? = MenuBackgroundHold(
        begin: { _ in nil }, end: { b.ended.append($0) })
      hold?.pairing(.connecting)
      hold = nil
      check("hold deinit: a refused task is never ended", b.ended.isEmpty)
    }
  }
}

// Fix pass 2: approval in the background keeps the connection until the trust ack is out.
extension TrustTests {
  static func backgroundWinddown() {
    // The route the viewer takes: approval in the background waits, it does not suspend now.
    check("after change: approval in the background suspends after trust",
      MenuPairingLifecycle.afterPairingChange(scene: .background, from: .verifying, to: .approved)
        == .suspendAfterTrust)
    check("after change: failure in the background suspends now",
      MenuPairingLifecycle.afterPairingChange(scene: .background, from: .verifying, to: .failed) == .suspendNow)
    check("after change: approval in the foreground does nothing",
      MenuPairingLifecycle.afterPairingChange(scene: .active, from: .verifying, to: .approved) == .none)
    check("after change: approval while inactive does nothing",
      MenuPairingLifecycle.afterPairingChange(scene: .inactive, from: .verifying, to: .approved) == .none)

    // verify, approved, a main-actor turn, then trust: the ack goes out before the suspend.
    do {
      var w = MenuApprovalWinddown()
      check("winddown: nothing waits before approval", !w.holding)
      let first = w.approved(scene: .background)
      check("winddown: approval in the background waits for trust, with a cap",
        first == .startCap(seconds: 5) && w.holding)
      // One main-actor turn passes with no timer: still holding, no suspend.
      check("winddown: still waiting after a turn", w.holding && w.step == .waitingForTrust)
      let ack = w.trustAckSent()
      check("winddown: the trust ack starts a short flush, not a suspend",
        ack == .startFlush(seconds: 0.4) && w.holding)
      check("winddown: a repeated ack does not extend the flush", w.trustAckSent() == .none)
      check("winddown: the flush ends in a suspend", w.timerFired() == .suspendNow && !w.holding)
      check("winddown: a stale timer after that does nothing", w.timerFired() == .none)
    }
    // No trust key (browser pairing): the cap suspends.
    do {
      var w = MenuApprovalWinddown()
      _ = w.approved(scene: .background)
      check("winddown: no trust, the cap suspends", w.timerFired() == .suspendNow && !w.holding)
    }
    // Foreground approval, or a second approval, never starts it.
    do {
      var w = MenuApprovalWinddown()
      check("winddown: foreground approval waits for nothing", w.approved(scene: .active) == .none && !w.holding)
      check("winddown: an ack outside a winddown does nothing", w.trustAckSent() == .none)
      _ = w.approved(scene: .background)
      check("winddown: approving twice does not restart it", w.approved(scene: .background) == .none)
      w.reset()
      check("winddown: reset (app came back) clears it", !w.holding && w.timerFired() == .none)
    }

    // The background task follows the winddown: held through approval until the suspend.
    do {
      var ended: [Int] = []
      var n = 0
      let hold = MenuBackgroundHold(begin: { _ in n += 1; return 600 + n }, end: { ended.append($0) })
      var w = MenuApprovalWinddown()
      hold.pairing(.connecting)
      hold.pairing(.verifying)
      _ = w.approved(scene: .background)
      hold.pairing(MenuPairingLifecycle.holdPhase(pairing: .approved, winddownHolding: w.holding))
      check("winddown hold: approval does not end the task yet", ended.isEmpty && hold.isHolding)
      _ = w.trustAckSent()
      hold.pairing(MenuPairingLifecycle.holdPhase(pairing: .approved, winddownHolding: w.holding))
      check("winddown hold: the flush keeps the task", ended.isEmpty && hold.isHolding)
      _ = w.timerFired()
      hold.pairing(MenuPairingLifecycle.holdPhase(pairing: .approved, winddownHolding: w.holding))
      check("winddown hold: the task ends once after the suspend", ended == [601] && !hold.isHolding)
    }
    check("hold phase: approval in the foreground follows the phase",
      MenuPairingLifecycle.holdPhase(pairing: .approved, winddownHolding: false) == .approved)
    check("hold phase: other phases are untouched",
      MenuPairingLifecycle.holdPhase(pairing: .failed, winddownHolding: true) == .failed)

    // S2: a deadline that fires after the app was away says the app left.
    let lost = MenuPairingLifecycle.lostWhileAwayMessage
    let slow = "The code wasn’t entered on your Mac in time. Scan the new QR."
    let silent = "Your Mac didn’t answer. Open the Pocketdive menu, keep it open and scan the new QR."
    for phase in [MenuPairingPhase.connecting, .verifying] {
      for fallback in [slow, silent] {
        check("deadline \(phase): away says the app left",
          MenuPairingLifecycle.deadlineMessage(pairing: phase, wasAway: true, fallback: fallback) == lost)
        check("deadline \(phase): never away keeps its own text",
          MenuPairingLifecycle.deadlineMessage(pairing: phase, wasAway: false, fallback: fallback) == fallback)
      }
    }
    check("deadline: a resume deadline keeps its own text even after being away",
      MenuPairingLifecycle.deadlineMessage(pairing: .idle, wasAway: true, fallback: silent) == silent)
    check("deadline: the away text never says expired", !lost.lowercased().contains("expired"))
  }
}
