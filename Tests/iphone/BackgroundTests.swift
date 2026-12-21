// SPDX-License-Identifier: GPL-3.0-only
// Acceptance tests for the iPhone track of "Pairing survives leaving the iPhone app" (items 1 to 3).
//
// APIs required in MenuInvite.swift (pure, no UIKit or SwiftUI, so they compile on macOS):
//   enum MenuPairingPhase: Equatable { case idle, connecting, verifying, approved, failed }
//       idle: no viewer or no pairing in flight. connecting: link pasted or QR scanned, no digits yet.
//       verifying: the six digits are on screen. approved: the Mac approved. failed: the pairing failed.
//   enum MenuScene: Equatable { case active, inactive, background }
//   struct MenuScenePlan: Equatable {
//     var coverScreen: Bool          // the privacy cover (everything that is not active)
//     var stopCapture: Bool          // camera, mic and voice stop (everything that is not active)
//     var closeLink: Bool            // link.close()
//     var suspendViewer: Bool        // menu?.suspend()
//     var holdBackgroundTask: Bool   // a UIApplication background task is held
//   }
//   enum MenuPairingLifecycle {
//     static func plan(scene: MenuScene, pairing: MenuPairingPhase) -> MenuScenePlan
//         The Home.onChange(of: phase) block follows this plan.
//     static func lossMessage(pairing: MenuPairingPhase, wasAway: Bool, error: MenuPairError?) -> String?
//         What the screen says when the pairing connection is lost. wasAway: the app left the
//         foreground at some point since the pairing started.
//     static let lostWhileAwayMessage: String
//     static let verifyHint: String
//   }
//   final class MenuBackgroundHold {
//     init(begin: @escaping (_ onExpiry: @escaping () -> Void) -> Int?, end: @escaping (Int) -> Void)
//         begin starts the background task (beginBackgroundTask with that expiration handler) and returns
//         its token, nil if the system refused (UIBackgroundTaskIdentifier.invalid). end ends it.
//     private(set) var isHolding: Bool
//     func pairing(_ phase: MenuPairingPhase)
//         Called on every phase change. Begins once when the phase becomes connecting or verifying.
//         Ends (exactly once per begin) on approved, failed, idle, or when the expiry handler fires.
//   }
import Foundation

extension TrustTests {
  static func background() {
    plan()
    hold()
    messages()
  }

  private static func plan() {
    let pairingPhases: [MenuPairingPhase] = [.connecting, .verifying]
    let otherPhases: [MenuPairingPhase] = [.idle, .approved, .failed]

    for phase in pairingPhases {
      let bg = MenuPairingLifecycle.plan(scene: .background, pairing: phase)
      check("plan \(phase): background keeps the link open", !bg.closeLink)
      check("plan \(phase): background does not suspend the viewer", !bg.suspendViewer)
      check("plan \(phase): background holds a background task", bg.holdBackgroundTask)
      check("plan \(phase): background still stops camera, mic and voice", bg.stopCapture)
      check("plan \(phase): background still covers the screen", bg.coverScreen)

      let inactive = MenuPairingLifecycle.plan(scene: .inactive, pairing: phase)
      check("plan \(phase): inactive keeps the pairing", !inactive.closeLink && !inactive.suspendViewer)
      check("plan \(phase): inactive stops capture and covers", inactive.stopCapture && inactive.coverScreen)
    }

    for phase in otherPhases {
      let bg = MenuPairingLifecycle.plan(scene: .background, pairing: phase)
      check("plan \(phase): background closes the link as before", bg.closeLink)
      check("plan \(phase): background suspends the viewer as before", bg.suspendViewer)
      check("plan \(phase): background holds no task", !bg.holdBackgroundTask)
      check("plan \(phase): background stops capture and covers", bg.stopCapture && bg.coverScreen)

      let inactive = MenuPairingLifecycle.plan(scene: .inactive, pairing: phase)
      check("plan \(phase): inactive does not close or suspend (today's behavior)",
        !inactive.closeLink && !inactive.suspendViewer && !inactive.holdBackgroundTask)
      check("plan \(phase): inactive stops capture and covers", inactive.stopCapture && inactive.coverScreen)
    }

    // Privacy invariant for every combination: capture stops and the cover shows whenever the app is not active.
    for scene in [MenuScene.active, .inactive, .background] {
      for phase in pairingPhases + otherPhases {
        let p = MenuPairingLifecycle.plan(scene: scene, pairing: phase)
        check("plan \(scene)/\(phase): capture stops iff not active", p.stopCapture == (scene != .active))
        check("plan \(scene)/\(phase): cover shows iff not active", p.coverScreen == (scene != .active))
        if scene == .active {
          check("plan \(scene)/\(phase): active closes and suspends nothing", !p.closeLink && !p.suspendViewer)
        }
      }
    }
  }

  private final class Ledger {
    var begun = 0
    var ended: [Int] = []
    var expiries: [() -> Void] = []
    var refuse = false
    var hold: MenuBackgroundHold!
    init() {
      hold = MenuBackgroundHold(
        begin: { [unowned self] onExpiry in
          if self.refuse { return nil }
          self.begun += 1
          self.expiries.append(onExpiry)
          return 100 + self.begun
        },
        end: { [unowned self] token in self.ended.append(token) })
    }
  }

  private static func hold() {
    // Nothing starts without a pairing.
    do {
      let l = Ledger()
      l.hold.pairing(.idle)
      check("hold: idle begins nothing", l.begun == 0 && !l.hold.isHolding)
    }

    // connecting begins once; digits and repeats do not begin a second one; approval ends it.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      check("hold: connecting begins a task", l.begun == 1 && l.hold.isHolding)
      l.hold.pairing(.connecting)
      l.hold.pairing(.verifying)
      l.hold.pairing(.verifying)
      check("hold: still one task through verifying", l.begun == 1 && l.ended.isEmpty && l.hold.isHolding)
      l.hold.pairing(.approved)
      check("hold: approval ends the task with its own token", l.ended == [101] && !l.hold.isHolding)
      l.hold.pairing(.approved)
      l.hold.pairing(.idle)
      check("hold: ended exactly once", l.ended == [101])
    }

    // failure ends it.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.hold.pairing(.failed)
      check("hold: failure ends the task", l.ended == [101] && !l.hold.isHolding)
      l.hold.pairing(.failed)
      check("hold: failure twice ends once", l.ended == [101])
    }

    // closing the viewer (back to idle) while holding ends it too.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.hold.pairing(.verifying)
      l.hold.pairing(.idle)
      check("hold: idle ends the task", l.ended == [101] && !l.hold.isHolding)
    }

    // the system's expiry handler ends it, once, and a later phase change does not end it again.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.hold.pairing(.verifying)
      check("hold: expiry handler was handed over", l.expiries.count == 1)
      l.expiries.first?()
      check("hold: expiry ends the task", l.ended == [101] && !l.hold.isHolding)
      l.hold.pairing(.failed)
      l.hold.pairing(.approved)
      check("hold: nothing ends twice after expiry", l.ended == [101])
    }

    // the same expiry firing twice ends once.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.expiries.first?()
      l.expiries.first?()
      check("hold: expiry twice ends once", l.ended == [101])
    }

    // an expiry that arrives after approval already ended the task does nothing.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.hold.pairing(.approved)
      l.expiries.first?()
      check("hold: late expiry after approval ends nothing more", l.ended == [101])
    }

    // a second pairing gets its own task with its own token.
    do {
      let l = Ledger()
      l.hold.pairing(.connecting)
      l.hold.pairing(.failed)
      l.hold.pairing(.idle)
      l.hold.pairing(.connecting)
      check("hold: a new pairing begins a new task", l.begun == 2 && l.hold.isHolding)
      l.hold.pairing(.approved)
      check("hold: the second task ends with the second token", l.ended == [101, 102])
    }

    // the system refuses a task: no hold, nothing to end, no crash.
    do {
      let l = Ledger()
      l.refuse = true
      l.hold.pairing(.connecting)
      check("hold: a refused task is not held", !l.hold.isHolding)
      l.hold.pairing(.verifying)
      l.hold.pairing(.approved)
      check("hold: a refused task is never ended", l.ended.isEmpty)
    }
  }

  private static func messages() {
    let lost = "Pocketdive closed before the code was entered. Paste the link or scan the QR again."
    let expired = MenuPairError.expired.errorDescription ?? ""
    check("copy: expired message is the existing one", expired == "This code expired. Open the Pocketdive menu and scan a fresh QR.")
    check("copy: lost while away, exact text", MenuPairingLifecycle.lostWhileAwayMessage == lost)
    check("copy: lost message is not the expired message", MenuPairingLifecycle.lostWhileAwayMessage != expired)
    check("copy: lost message never says expired", !MenuPairingLifecycle.lostWhileAwayMessage.lowercased().contains("expired"))

    for phase in [MenuPairingPhase.connecting, .verifying] {
      check("loss \(phase): away, no error", MenuPairingLifecycle.lossMessage(pairing: phase, wasAway: true, error: nil) == lost)
      check("loss \(phase): away, expired never reads as expired",
        MenuPairingLifecycle.lossMessage(pairing: phase, wasAway: true, error: .expired) == lost)
      check("loss \(phase): away, service unavailable",
        MenuPairingLifecycle.lossMessage(pairing: phase, wasAway: true, error: .unavailable) == lost)
      check("loss \(phase): in the foreground, expired keeps its own message",
        MenuPairingLifecycle.lossMessage(pairing: phase, wasAway: false, error: .expired) == expired)
      check("loss \(phase): in the foreground, nothing to say without an error",
        MenuPairingLifecycle.lossMessage(pairing: phase, wasAway: false, error: nil) == nil)
    }
    // An approved session keeps today's messages even after being away.
    check("loss approved: away, unavailable keeps its own message",
      MenuPairingLifecycle.lossMessage(pairing: .approved, wasAway: true, error: .unavailable)
        == MenuPairError.unavailable.errorDescription)

    let hint = MenuPairingLifecycle.verifyHint
    check("copy: verify hint tells them to type the code on the Mac", hint.contains("Type this code on your Mac"))
    check("copy: verify hint says they can switch apps", hint.contains("switch apps"))
    check("copy: verify hint says it stays connected", hint.lowercased().contains("stays connected"))
    for (name, text) in [("lost", MenuPairingLifecycle.lostWhileAwayMessage), ("verify hint", hint)] {
      check("copy: no dashes in \(name)", !text.contains("\u{2014}") && !text.contains("\u{2013}") && !text.isEmpty)
    }
  }
}
