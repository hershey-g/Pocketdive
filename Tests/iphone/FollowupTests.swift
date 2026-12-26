// SPDX-License-Identifier: GPL-3.0-only
// Acceptance tests for the iPhone side of the trusted iPhone follow-ups (items 1 to 3 of the iphone track).
//
// APIs required in MenuInvite.swift:
//   MenuTrust.closeMeansForgotten(_ value: String) -> Bool
//       true only for exactly "end" or "forgot". The wake in MenuSignaling uses it instead of == "end".
//   struct MenuForgottenHandling: Equatable { var deleteTrusted: Bool; var message: String? }
//   MenuTrust.handleClose(_ value: String?, mailboxIsTrusted: Bool) -> MenuForgottenHandling
//       A trusted mailbox with a forgotten close: delete the trusted Keychain item and show forgottenMessage.
//       Anything else (no close, another value, or a session that is not on the trusted mailbox) never
//       deletes the trusted item.
//   enum MenuWelcomeTrust: Equatable { case ignore, save, resendAck }
//   MenuTrust.onWelcome(trust: String?, resumed: Bool, savedKey: String?) -> MenuWelcomeTrust
//       savedKey is the T this session already holds (nil if none was saved, e.g. the save failed).
//       .save: first sight of a valid key, store it (then shouldSendTrusted decides about the ack).
//       .resendAck: the same key again, send {"type":"trusted"} again without saving twice.
//       .ignore: resumed connection, no or malformed key, or a different key than the one already held.
//   protocol TrustedItems: AnyObject {
//     func exists(_ account: String) -> Bool
//     func add(_ account: String, link: String, id: String) throws      // throws if the account exists
//     func delete(_ account: String)                                    // missing account is fine
//     func rename(_ from: String, to: String) throws                    // throws if `to` exists or `from` is missing
//   }
//   MenuTrust.trustedAccount ("menu-trusted"), MenuTrust.stagingAccount ("menu-trusted-new"),
//   MenuTrust.backupAccount ("menu-trusted-old")
//   MenuTrust.clearTrusted(in:) deletes all three accounts.
//   MenuTrust.shouldAskReplace(welcomeKey:questionOpen:replacingKey:declinedKey:) -> Bool
//   MenuTrust.swapTrusted(link: String, id: String, in items: TrustedItems) throws
//       Puts the new trusted key in place. Must not lose the old one when an operation fails.
import Foundation

private struct FakeFault: Error {}

/// An in-memory Keychain with the same duplicate rules. Operations are numbered from 0; the ones in
/// `faults` fail (a failing delete silently does nothing).
private final class FakeItems: TrustedItems {
  var items: [String: (link: String, id: String)] = [:]
  var faults: Set<Int> = []
  var op = 0

  private func faulty() -> Bool {
    defer { op += 1 }
    return faults.contains(op)
  }
  func exists(_ account: String) -> Bool { items[account] != nil }
  func add(_ account: String, link: String, id: String) throws {
    if faulty() || items[account] != nil { throw FakeFault() }
    items[account] = (link, id)
  }
  func delete(_ account: String) {
    if faulty() { return }
    items[account] = nil
  }
  func rename(_ from: String, to: String) throws {
    if faulty() || items[from] == nil || items[to] != nil { throw FakeFault() }
    items[to] = items[from]
    items[from] = nil
  }
}

extension TrustTests {
  static func followups() {
    let origin = "https://pocketdive.ai"
    let key = encode(keyBytes(3))
    let other = encode(keyBytes(90))

    // Item 1: only an exact end or forgot means the Mac forgot this phone.
    check("close: end", MenuTrust.closeMeansForgotten("end"))
    check("close: forgot", MenuTrust.closeMeansForgotten("forgot"))
    for bad in [
      "", " ", "End", "END", "Forgot", "FORGOT", "end ", " end", "forgot\n", "end\n", "ended", "forgotten", "forget",
      "bye", "close", "en", "for", "end\u{0}", "\"end\"", "end,forgot", "forgot forgot",
    ] {
      check("close: rejects \(bad.debugDescription)", !MenuTrust.closeMeansForgotten(bad))
    }

    let forgotten = MenuTrust.handleClose("forgot", mailboxIsTrusted: true)
    check("handle: forgot on the trusted mailbox deletes T", forgotten.deleteTrusted)
    check("handle: forgot shows the forgotten copy", forgotten.message == MenuTrust.forgottenMessage)
    let ended = MenuTrust.handleClose("end", mailboxIsTrusted: true)
    check("handle: end on the trusted mailbox deletes T", ended.deleteTrusted && ended.message == MenuTrust.forgottenMessage)
    for value in [nil, "", "later", "End", "forgot ", "ended"] as [String?] {
      let result = MenuTrust.handleClose(value, mailboxIsTrusted: true)
      check("handle: \(String(describing: value)) on the trusted mailbox keeps T", !result.deleteTrusted && result.message == nil)
    }
    for value in ["end", "forgot"] {
      let result = MenuTrust.handleClose(value, mailboxIsTrusted: false)
      check("handle: \(value) on a normal session never deletes T",
        !result.deleteTrusted && result.message != MenuTrust.forgottenMessage)
    }
    check("handle: forgotten copy",
      MenuTrust.forgottenMessage == "This Mac forgot your iPhone. Scan a fresh QR to pair again.")

    // Item 2: the trusted confirmation can be sent again for a repeated welcome, never after a failed save.
    check("welcome: first valid key is saved", MenuTrust.onWelcome(trust: key, resumed: false, savedKey: nil) == .save)
    check("welcome: the same key again is acknowledged again, not saved twice",
      MenuTrust.onWelcome(trust: key, resumed: false, savedKey: key) == .resendAck)
    check("welcome: a different key than the saved one is ignored",
      MenuTrust.onWelcome(trust: other, resumed: false, savedKey: key) == .ignore)
    check("welcome: a resumed connection is never saved or acknowledged",
      MenuTrust.onWelcome(trust: key, resumed: true, savedKey: nil) == .ignore
        && MenuTrust.onWelcome(trust: key, resumed: true, savedKey: key) == .ignore)
    check("welcome: no trust field", MenuTrust.onWelcome(trust: nil, resumed: false, savedKey: nil) == .ignore
      && MenuTrust.onWelcome(trust: nil, resumed: false, savedKey: key) == .ignore)
    for (name, bad) in [
      ("empty", ""), ("short", String(key.dropLast())), ("long", key + "A"), ("padded", String(key.dropLast()) + "="),
      ("plus", String(key.dropLast()) + "+"), ("newline", key + "\n"), ("link", origin + "/#pocket=" + key),
    ] {
      check("welcome: rejects \(name) key",
        MenuTrust.onWelcome(trust: bad, resumed: false, savedKey: nil) == .ignore
          && MenuTrust.onWelcome(trust: bad, resumed: false, savedKey: key) == .ignore)
    }
    // A failed save leaves savedKey nil: the next welcome tries again, and nothing was acknowledged.
    check("welcome: a failed save is retried on the next welcome",
      MenuTrust.onWelcome(trust: key, resumed: false, savedKey: nil) == .save)
    check("ack: never when the save failed",
      !MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: false, saved: false))
    check("ack: again for a repeated welcome once saved",
      MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: false, saved: true))
    check("ack: never on a resume",
      !MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: true, saved: true))

    // Item 3: a failed swap never loses the old trusted key.
    check("swap: account names", MenuTrust.trustedAccount == "menu-trusted" && MenuTrust.stagingAccount == "menu-trusted-new")
    let trusted = MenuTrust.trustedAccount, staging = MenuTrust.stagingAccount
    let oldItem = (link: origin + "/#pocket=" + key, id: "old-id")
    let newItem = (link: origin + "/#pocket=" + other, id: "new-id")

    func fresh(withOld: Bool) -> FakeItems {
      let items = FakeItems()
      if withOld { items.items[trusted] = oldItem }
      return items
    }
    func run(_ items: FakeItems) -> Bool {
      do {
        try MenuTrust.swapTrusted(link: newItem.link, id: newItem.id, in: items)
        return true
      } catch { return false }
    }

    // No faults: the new key is in place and nothing else is left behind.
    for withOld in [true, false] {
      let items = fresh(withOld: withOld)
      let ok = run(items)
      check("swap: clean run succeeds (old \(withOld))", ok)
      check("swap: clean run leaves exactly the new key (old \(withOld))",
        items.items.count == 1 && items.items[trusted]?.link == newItem.link && items.items[trusted]?.id == newItem.id)
    }

    // One failing operation anywhere: the old key is still there (or the new one replaced it),
    // and success is only reported when the new key is in place.
    var single = 0
    for withOld in [true, false] {
      for n in 0..<10 {
        let items = fresh(withOld: withOld)
        items.faults = [n]
        let ok = run(items)
        let held = items.items[trusted]
        let isOld = held?.link == oldItem.link && held?.id == oldItem.id
        let isNew = held?.link == newItem.link && held?.id == newItem.id
        if ok {
          check("swap: fault \(n), old \(withOld): success means the new key is in place", isNew)
        } else if withOld {
          check("swap: fault \(n): a failed swap keeps the trusted key (old or new)", isOld || isNew)
        }
        single += 1
      }
    }
    check("swap: single fault matrix ran", single == 20)

    // Two failing operations: the trusted slot still holds the old key or the new one (never only a
    // staging or backup copy), and success is only reported when the new key is in place.
    for n in 0..<10 {
      for m in (n + 1)..<10 {
        let items = fresh(withOld: true)
        items.faults = [n, m]
        let ok = run(items)
        let held = items.items[trusted]
        let isOld = held?.link == oldItem.link && held?.id == oldItem.id
        let isNew = held?.link == newItem.link && held?.id == newItem.id
        check("swap: faults \(n)+\(m): the trusted slot holds the old or the new key", isOld || isNew)
        if ok {
          check("swap: faults \(n)+\(m): success means the new key is in place", isNew)
        }
      }
    }

    // A swap that cannot add the new key puts the old one back and reports the failure.
    do {
      let items = fresh(withOld: true)
      items.faults = [1]  // op 0 moves the old key aside, op 1 is the add
      check("swap: failed add reports failure", !run(items))
      check("swap: failed add restores exactly the old key",
        items.items.count == 1 && items.items[trusted]?.id == oldItem.id)
    }

    // An interrupted swap left the old key only in the backup account: the next swap recovers it.
    do {
      let items = fresh(withOld: false)
      items.items[MenuTrust.backupAccount] = oldItem
      items.faults = [0]  // recovery rename works only if ops are numbered from the first mutation
      _ = run(items)
      let held = items.items[trusted]
      check("swap: a stranded backup is never lost", held?.id == oldItem.id || held?.id == newItem.id)
    }

    // Forget leaves no copy of T in any account, even after a faulted swap.
    for n in 0..<10 {
      let items = fresh(withOld: true)
      items.items[staging] = oldItem
      items.faults = [n, n + 1]
      _ = run(items)
      items.faults = []
      MenuTrust.clearTrusted(in: items)
      check("clear: after faulted swap \(n) no account is left", items.items.isEmpty)
    }

    // Item 4 of the fix pass: a repeated welcome for the key a Replace is already saving must not
    // raise the question again. Another key, or a key answered Keep, behaves as before.
    let k = encode(keyBytes(40)), k2 = encode(keyBytes(41))
    check("replace: asks on a first different key",
      MenuTrust.shouldAskReplace(welcomeKey: k, questionOpen: false, replacingKey: nil, declinedKey: nil))
    check("replace: not while a question is open",
      !MenuTrust.shouldAskReplace(welcomeKey: k, questionOpen: true, replacingKey: nil, declinedKey: nil))
    check("replace: not for the key being replaced right now",
      !MenuTrust.shouldAskReplace(welcomeKey: k, questionOpen: false, replacingKey: k, declinedKey: nil))
    check("replace: a different key is still asked while another replaces",
      MenuTrust.shouldAskReplace(welcomeKey: k2, questionOpen: false, replacingKey: k, declinedKey: nil))
    check("replace: not for a key answered Keep",
      !MenuTrust.shouldAskReplace(welcomeKey: k, questionOpen: false, replacingKey: nil, declinedKey: k))
    check("pair error: ended carries the close value",
      { if case MenuPairError.ended("forgot") = MenuPairError.ended("forgot") { return true } else { return false } }())

    // Gate fix pass: an app killed mid-swap leaves the old key only in the backup account.
    do {
      let items = FakeItems()
      items.items[MenuTrust.backupAccount] = (link: origin + "/#pocket=" + key, id: "old-id")
      MenuTrust.recoverTrusted(in: items)
      check("recover: a stranded backup becomes the trusted key",
        items.items[MenuTrust.trustedAccount]?.id == "old-id" && items.items[MenuTrust.backupAccount] == nil)
      check("recover: a Mac is trusted again", items.exists(MenuTrust.trustedAccount))
    }
    do {
      let items = FakeItems()
      items.items[MenuTrust.trustedAccount] = (link: "new", id: "new-id")
      items.items[MenuTrust.backupAccount] = (link: "old", id: "old-id")
      MenuTrust.recoverTrusted(in: items)
      check("recover: with both present the live key stays and the backup goes",
        items.items[MenuTrust.trustedAccount]?.id == "new-id" && items.items[MenuTrust.backupAccount] == nil)
    }
    do {
      let items = FakeItems()
      items.items[MenuTrust.trustedAccount] = (link: "cur", id: "cur-id")
      MenuTrust.recoverTrusted(in: items)
      check("recover: nothing to do leaves the key alone", items.items.count == 1 && items.items[MenuTrust.trustedAccount]?.id == "cur-id")
      let empty = FakeItems()
      MenuTrust.recoverTrusted(in: empty)
      check("recover: nothing at all stays empty", empty.items.isEmpty)
    }
    do {
      let items = FakeItems()
      items.items[MenuTrust.backupAccount] = (link: "old", id: "old-id")
      items.faults = [0]  // the rename fails: the backup must stay for the next try
      MenuTrust.recoverTrusted(in: items)
      check("recover: a failed rename keeps the backup", items.items[MenuTrust.backupAccount]?.id == "old-id")
    }

    // Gate fix pass: the phone outlasts the Mac's 90 s digit window.
    check("digits: phone waits longer than the Mac", MenuTrust.digitWaitSeconds > MenuTrust.macDigitWaitSeconds)
    check("digits: phone waits 100 s", MenuTrust.digitWaitSeconds == 100)

    // Resume signaling pace: a few quick waits, then the usual cadence.
    check("pace: resume offer",
      (0..<5).map { MenuPace.offerDelay(resuming: true, miss: $0) } == [120, 200, 320, 500, 500])
    check("pace: fresh offer",
      (0..<5).allSatisfy { MenuPace.offerDelay(resuming: false, miss: $0) == 500 })
    let hellos = MenuPace.helloDelays(resuming: true)
    check("pace: resume hello starts quick then usual", Array(hellos.prefix(5)) == [120, 200, 320, 1100, 1100])
    check("pace: resume hello window and bound", hellos.reduce(0, +) == 23 * 1100 && hellos.count == 26)
    check("pace: fresh hello unchanged", MenuPace.helloDelays(resuming: false) == [350, 650, 900, 1250, 1650])
  }
}
