// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Security
import SwiftUI

private final class MemoryTrustStore: TrustStore {
  var value: String?
  var saves = 0
  /// A Keychain that refuses to delete: clear() reports failure and keeps the key.
  var failDelete = false
  var deletes = 0
  func load() -> String? { value }
  func save(_ trust: String) { value = trust; saves += 1 }
  func clear() -> Bool {
    deletes += 1
    if failDelete { return false }
    value = nil
    return true
  }
}

/// A throwaway preferences suite, so a test never writes the real app's settings.
private func testDefaults(_ name: String = UUID().uuidString) -> UserDefaults {
  let suite = "local.pocketdive.mac.selftest." + name
  let d = UserDefaults(suiteName: suite)!
  d.removePersistentDomain(forName: suite)
  return d
}

private final class LaunchLog {
  var args: [[String]] = []
  var pipes: [Pipe] = []
}

/// Everything currently readable on a pipe, without ever blocking. "" also means EOF or nothing written.
private func drained(_ pipe: Pipe) -> String {
  let fd = pipe.fileHandleForReading.fileDescriptor
  _ = fcntl(fd, F_SETFL, O_NONBLOCK)
  var out = [UInt8]()
  var buffer = [UInt8](repeating: 0, count: 256)
  while true {
    let n = read(fd, &buffer, buffer.count)
    if n <= 0 { break }
    out += buffer[..<n]
  }
  return String(decoding: out, as: UTF8.self)
}

/// True once the writer side is closed, i.e. the helper was stopped. Unread data is discarded first.
private func isClosed(_ pipe: Pipe) -> Bool {
  let fd = pipe.fileHandleForReading.fileDescriptor
  _ = fcntl(fd, F_SETFL, O_NONBLOCK)
  var buffer = [UInt8](repeating: 0, count: 256)
  while true {
    let n = read(fd, &buffer, buffer.count)
    if n < 0 { return false }
    if n == 0 { return true }
  }
}

@MainActor extension Model {
  // Exercise the QR gate without asking macOS for a permission or making a room.
  func testSetup() -> Bool {
    guard testMode, child == nil, testStopListening(), testRemotePair(), testTrust(), testTrustLifecycle(), testFollowups(), testPairCode(), testRemoteCode(), testPairedCard(), testMainMenuXR(), testPairedXR(), testPairhopConsent(), testRememberedPointer(), testQAFixes(), testSkydiveLaunch() else { return false }
    let sample = Model(defaults: testDefaults())
    sample.testMode = true
    sample.continueWithoutVoice()
    guard sample.viewOnly, !sample.readyForQR, sample.child == nil else { return false }
    sample.screenOK = true
    guard sample.readyForQR, sample.child == nil else { return false }
    sample.screenOK = false
    sample.viewOnly = false
    sample.driver = true
    sample.skydiveOK = true
    sample.accessOK = false
    guard !sample.readyForQR else { return false }
    let host = NSHostingController(rootView: Panel(m: sample))
    let measured = host.sizeThatFits(in: CGSize(width: 358, height: sample.menuHeight))
    guard measured.height < 400, abs(measured.height - host.view.fittingSize.height) < 1 else { return false }
    sample.screenOK = true
    guard sample.readyForQR == !sample.autoListen else { return false }
    sample.accessOK = true
    guard sample.readyForQR, MenuMark.image().isTemplate, MenuMark.image().isValid else { return false }
    sample.pocket = true
    sample.popoverOpen = true
    let testKey = String(repeating: "A", count: 43)
    sample.event("pocket https://example.org/#pocket=" + testKey)
    guard sample.qr == nil, !sample.pocket else { return false }
    sample.pocket = true
    let site = pairhopSite.absoluteString
    sample.event("pocket " + site + "/#pocket=" + testKey)
    guard sample.qr != nil, sample.pocketLink == site + "/#pocket=" + testKey else { return false }
    // A visible code means closing the menu pops it out instead of dropping the phone.
    guard sample.pairingPending, sample.shouldPopOut else { return false }
    sample.remote = true
    guard !sample.shouldPopOut else { return false }
    sample.remote = false
    // A popped-out code that runs out stops instead of rotating forever.
    sample.poppedOut = true
    guard !sample.shouldPopOut else { return false }
    sample.codeExpired()
    guard !sample.pocket, sample.qr == nil, sample.child == nil else { return false }
    sample.poppedOut = false
    sample.pocket = true
    sample.event("pocket " + site + "/#pocket=" + testKey)
    guard sample.qr != nil else { return false }
    // Closing the pairing window cancels pairing right away.
    sample.poppedOut = true
    sample.pairWindowClosed()
    guard !sample.pocket, sample.qr == nil, !sample.poppedOut, !sample.popoverOpen else { return false }
    sample.popoverOpen = true
    sample.pocket = true
    sample.event("pocket " + site + "/#pocket=" + testKey)
    guard sample.qr != nil else { return false }
    let fallback = URL(string: "https://pocketdive.ai")!
    guard configuredSite(nil) == fallback, configuredSite("http://a.example") == fallback,
      configuredSite("https://a.example/x") == fallback, configuredSite("https://a.example:444") == fallback,
      configuredSite("https://A.example") == fallback, configuredSite("https://evil.example%40a.example") == fallback,
      configuredSite("https://a.example%2Fx") == fallback, configuredSite("https://a.example/?q") == fallback,
      configuredSite("https://a.example/").absoluteString == "https://a.example"
    else { return false }
    sample.event("session pocket")
    guard !sample.connected, !sample.pocket, sample.pocketLink == nil else { return false }
    sample.pocket = true
    sample.event("verify phone")
    guard sample.verifyingPhone, !sample.canApprove else { return false }
    guard sample.pairingPending else { return false }
    for invalid in ["1", "00000", "a12345", "1234567", "１２３４５６"] {
      sample.phoneDigits = invalid
      guard !sample.canApprove else { return false }
    }
    sample.phoneDigits = "001234"
    guard sample.canApprove else { return false }
    // Closing the menu keeps the pending pairing (it reopens for the digits)
    // but drops typed digits and refuses approval until it is open again.
    sample.dismissed()
    guard !sample.canApprove, sample.verifyingPhone, sample.pocket, sample.phoneDigits.isEmpty else { return false }
    sample.stop()
    let rects = [CGRect(x: 0, y: 0, width: 1512, height: 949),
                 CGRect(x: -1024, y: 40, width: 1024, height: 540),
                 CGRect(x: 80, y: -900, width: 1280, height: 800)]
    for area in rects {
      for x in [area.minX, area.midX + 280, area.maxX] {
        let anchor = CGRect(x: x - 14, y: area.maxY, width: 28, height: 33)
        for height in [310, 440, 580, 700] {
          let result = MenuPlacement.frame(size: CGSize(width: 358, height: height),
                                           anchor: anchor, visible: area)
          guard area.contains(result), result.width == 358 else { return false }
          guard result.maxY == area.maxY - 6 else { return false }
        }
      }
    }
    return true
  }

  // Trusted iPhone logic. Uses an in-memory store, never the real Keychain, and never launches the helper.
  //
  // APIs assumed on Model / at file scope (Mac/):
  //   protocol TrustStore { func load() -> String?; func save(_ trust: String); func clear() }
  //   var trustStore: TrustStore            (default: Keychain store, local.pocketdive.mac.trust / iphone)
  //   var trustedListening: Bool            (internal, settable)
  //   var candidateTrust: String?           (internal, settable; the T written to the helper on a QR launch)
  //   var screenLocked: Bool                (internal, settable; true while the screen is locked or the Mac sleeps)
  //   var hasTrustedIPhone: Bool            (trustStore.load() != nil)
  //   var shouldListenTrusted: Bool         (all gating except testMode)
  //   event("session trusted") writes "visible\n" to `input` synchronously, before event() returns
  //   func startTrustedListener()           (guards on shouldListenTrusted and !testMode, so a no-op here)
  //   func forgetTrustedIPhone()
  //   func trustedArguments(displays: [UInt32]) -> [String]
  //   static func makeTrustKey() -> String
  //   static func trustLine(_ trust: String) -> Data
  private func testTrust() -> Bool {
    let first = String(repeating: "A", count: 43)
    let second = String(repeating: "B", count: 43)
    let old = String(repeating: "C", count: 43)
    let site = pairhopSite.absoluteString
    let sample = Model(defaults: testDefaults())
    sample.testMode = true
    let store = MemoryTrustStore()
    sample.trustStore = store

    // Fresh keys look like pocket keys and are never repeated.
    let k1 = Model.makeTrustKey(), k2 = Model.makeTrustKey()
    for k in [k1, k2] {
      guard k.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil else { return false }
    }
    guard k1 != k2 else { return false }
    guard Model.trustLine(first) == Data(("trust " + first + "\n").utf8) else { return false }

    // Listener gating: only when idle with a stored T.
    guard !sample.hasTrustedIPhone, !sample.shouldListenTrusted else { return false }
    store.value = old
    guard sample.hasTrustedIPhone, sample.shouldListenTrusted, !sample.trustedListening else { return false }
    sample.privateMode = true
    guard !sample.shouldListenTrusted else { return false }
    sample.privateMode = false
    guard sample.shouldListenTrusted else { return false }
    sample.connected = true
    guard !sample.shouldListenTrusted else { return false }
    sample.connected = false
    sample.pocket = true
    sample.event("pocket " + site + "/#pocket=" + first)
    guard sample.qr != nil, !sample.shouldListenTrusted else { return false }
    sample.stop()
    guard sample.shouldListenTrusted else { return false }
    sample.screenLocked = true
    guard !sample.shouldListenTrusted else { return false }
    sample.screenLocked = false
    sample.browser = true
    guard !sample.shouldListenTrusted else { return false }
    sample.browser = false
    sample.child = Process()
    guard !sample.shouldListenTrusted else { return false }
    sample.child = nil
    guard sample.shouldListenTrusted else { return false }
    store.value = nil
    guard !sample.shouldListenTrusted else { return false }
    store.value = old
    // Test mode never launches a helper.
    sample.startTrustedListener()
    guard sample.child == nil, !sample.trustedListening, !sample.pocket else { return false }

    // The trusted launch is a headless -pocket -trusted helper with the same voice fallback as a QR session.
    sample.viewOnly = true
    let view = sample.trustedArguments(displays: [7, 9])
    guard view.contains("-panel"), view.contains("-pocket"), view.contains("-trusted"),
      view.contains("-no-voice"), !view.contains("-sync-voice"),
      let at = view.firstIndex(of: "-displays"), view.indices.contains(at + 1), view[at + 1] == "7,9",
      !view.contains(old), !view.contains(where: { $0.contains(old) })
    else { return false }
    sample.viewOnly = false
    let voiceArgs = sample.trustedArguments(displays: [1])
    guard !voiceArgs.contains("-no-voice"), voiceArgs.contains("-sync-voice") == sample.autoListen,
      voiceArgs.contains("-trusted")
    else { return false }

    // session trusted: accepted only while the trusted listener runs.
    func fakeSession(listening: Bool) -> Pipe {
      sample.stop()
      let pipe = Pipe()
      sample.child = Process()
      sample.input = pipe
      sample.trustedListening = listening
      return pipe
    }
    let trustedPipe = fakeSession(listening: true)
    let reader = trustedPipe.fileHandleForReading
    _ = fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK)
    sample.event("session trusted")
    guard sample.connected, sample.peer == "Your iPhone", sample.trustedListening, !sample.pocket, sample.qr == nil,
      sample.child != nil
    else { return false }
    // The Mac acknowledges visibility itself, synchronously: no menu to close, no digits.
    var buffer = [UInt8](repeating: 0, count: 64)
    let got = read(reader.fileDescriptor, &buffer, buffer.count)
    guard got > 0, String(decoding: buffer[..<got], as: UTF8.self) == "visible\n" else { return false }
    guard !sample.shouldListenTrusted else { return false }
    sample.stop()
    guard !sample.trustedListening, !sample.connected, sample.child == nil else { return false }
    guard store.value == old else { return false }
    // Fail closed everywhere else.
    let idlePipe = fakeSession(listening: false)
    sample.event("session trusted")
    guard !sample.connected, sample.child == nil, sample.input == nil, !sample.trustedListening,
      drained(idlePipe).isEmpty
    else { return false }
    let pocketPipe = fakeSession(listening: false)
    sample.pocket = true
    sample.event("session trusted")
    guard !sample.connected, sample.child == nil, !sample.pocket, drained(pocketPipe).isEmpty else { return false }
    // A code pairing session must not appear while only listening.
    let mixedPipe = fakeSession(listening: true)
    sample.event("session pocket")
    guard !sample.connected, sample.child == nil, !sample.trustedListening, store.value == old,
      drained(mixedPipe).isEmpty
    else { return false }
    // A QR on screen means fail closed: never capture with a code showing.
    let qrPipe = fakeSession(listening: true)
    sample.qr = NSImage(size: NSSize(width: 1, height: 1))
    sample.event("session trusted")
    guard !sample.connected, sample.child == nil, !sample.trustedListening, drained(qrPipe).isEmpty else { return false }
    // With the menu open, the popover closes before anything says visible.
    let menuPipe = fakeSession(listening: true)
    sample.popoverOpen = true
    var popoverClosed = false
    var wroteBeforeClose = false
    sample.closePopover = {
      popoverClosed = true
      wroteBeforeClose = !drained(menuPipe).isEmpty
    }
    sample.event("session trusted")
    guard sample.connected, popoverClosed, !wroteBeforeClose, drained(menuPipe) == "visible\n" else { return false }
    sample.closePopover = nil
    sample.popoverOpen = false
    sample.stop()
    // session trusted never saves a candidate.
    _ = fakeSession(listening: true)
    sample.candidateTrust = first
    sample.event("session trusted")
    guard store.value == old, store.saves == 0 else { return false }
    sample.stop()
    store.saves = 0

    // Candidate T is saved only after a code-approved session pocket.
    func startPairing(candidate: String?) {
      sample.stop()
      sample.input = Pipe()
      sample.child = Process()
      sample.pocket = true
      sample.popoverOpen = true
      sample.candidateTrust = candidate
      sample.event("pocket " + site + "/#pocket=" + second)
    }
    // 1. Pairing abandoned before the digits: stored T survives.
    startPairing(candidate: first)
    sample.stop()
    guard store.value == old, store.saves == 0 else { return false }
    // 2. session pocket without submitted digits: no save, fail closed.
    startPairing(candidate: first)
    sample.event("verify phone")
    sample.event("session pocket")
    guard !sample.connected, store.value == old, store.saves == 0 else { return false }
    // 3. Digits typed and approved, then session pocket: still not saved (a browser pairing looks the same).
    //    Only the iPhone app's confirmation (trust stored) replaces the old T.
    startPairing(candidate: first)
    sample.event("trust stored")
    guard store.value == old, store.saves == 0 else { return false }  // before the session is connected
    sample.event("verify phone")
    sample.phoneDigits = "123456"
    guard sample.canApprove else { return false }
    sample.approvePhone()
    guard store.value == old else { return false }
    sample.event("session pocket")
    guard sample.connected, store.value == old, store.saves == 0, sample.candidateTrust == first else { return false }
    sample.event("trust stored")
    guard sample.connected, store.value == first, store.saves == 1, sample.candidateTrust == nil,
      sample.hasTrustedIPhone
    else { return false }
    sample.event("trust stored")  // repeated: nothing more to save
    guard store.saves == 1 else { return false }
    sample.stop()
    guard store.value == first else { return false }
    // 3b. A browser pairing never sends the confirmation: the stored T stays.
    startPairing(candidate: second)
    sample.event("verify phone")
    sample.phoneDigits = "123456"
    sample.approvePhone()
    sample.event("session pocket")
    guard sample.connected, store.value == first, store.saves == 1 else { return false }
    sample.stop()
    guard store.value == first, store.saves == 1 else { return false }
    // 3c. trust stored is ignored from a trusted listener and outside a connected pairing.
    _ = fakeSession(listening: true)
    sample.candidateTrust = second
    sample.event("trust stored")
    guard store.saves == 1, store.value == first, sample.child != nil else { return false }
    sample.stop()
    // 4. No candidate (helper without T): an approved session leaves the stored T alone.
    startPairing(candidate: nil)
    sample.event("verify phone")
    sample.phoneDigits = "123456"
    sample.approvePhone()
    sample.event("session pocket")
    guard sample.connected, store.value == first, store.saves == 1 else { return false }
    sample.stop()
    // 5. A failed helper after the digits never deletes or replaces T.
    startPairing(candidate: second)
    sample.event("verify phone")
    sample.phoneDigits = "123456"
    sample.approvePhone()
    sample.stop()
    guard store.value == first, store.saves == 1 else { return false }

    // trust revoked clears T and stops the listener, also during a trusted session.
    _ = fakeSession(listening: true)
    sample.event("trust revoked")
    guard store.value == nil, !sample.hasTrustedIPhone, sample.child == nil, !sample.trustedListening,
      !sample.shouldListenTrusted
    else { return false }
    store.value = first
    _ = fakeSession(listening: true)
    sample.event("session trusted")
    guard sample.connected else { return false }
    sample.event("trust revoked")
    guard store.value == nil, !sample.connected, sample.child == nil, !sample.trustedListening else { return false }

    // trust revoked only counts from a trusted helper. Anywhere else it stops and keeps T.
    store.value = first
    let revokePipe = fakeSession(listening: false)
    sample.pocket = true
    sample.event("trust revoked")
    guard store.value == first, sample.child == nil, !sample.pocket, drained(revokePipe).isEmpty else { return false }
    sample.stop()
    sample.event("trust revoked")
    guard store.value == first else { return false }

    // Forget deletes T and stops the listener.
    store.value = first
    _ = fakeSession(listening: true)
    sample.forgetTrustedIPhone()
    guard store.value == nil, !sample.hasTrustedIPhone, sample.child == nil, !sample.trustedListening,
      !sample.shouldListenTrusted
    else { return false }
    // Forget with nothing running still clears T.
    store.value = first
    sample.stop()
    sample.forgetTrustedIPhone()
    guard store.value == nil else { return false }
    return true
  }

  // Listener lifecycle (decision 7). A fake launcher stands in for the helper process, so nothing real starts.
  //
  // More APIs assumed on Model:
  //   var launcher: (@MainActor ([String]) -> Void)?   nil = real launch (and nothing at all in testMode).
  //     The launcher must start a helper, i.e. set `child` and `input`. After it returns, Model writes
  //     "trust <T>\n" (and "seen <hex>\n" if a digest is known, listener launches only) to `input`,
  //     synchronously. Every helper launch goes through it: the trusted listener AND startPocket's QR launch.
  //   startPocket() stops an idle trusted listener first, sets candidateTrust and writes "trust <candidate>\n".
  //   func helperExited(_ process: Process)    (terminationHandler body; ignored unless process === child)
  //   func endSession()                        (End session button: stop(), then restart the listener)
  //   func screenDidLock()                     (lock or sleep: sets screenLocked, stops the listener and any session)
  //   func screenDidUnlock()                   (unlock or wake: clears screenLocked, restarts the listener)
  //   event("trust seen <64 lowercase hex>")   (kept in memory only, while trustedListening or a trusted session)
  //   event("session -") during a trusted session ends it and relaunches the listener.
  //   privateSharing(false), dismissed() (menu closed without a pairing) and helperExited relaunch it too.
  private func testTrustLifecycle() -> Bool {
    let old = String(repeating: "C", count: 43)
    let site = pairhopSite.absoluteString
    let hex1 = String(repeating: "ab", count: 32)
    let hex2 = String(repeating: "0f", count: 32)
    func bad(_ label: String) -> Bool { print("FAIL trust lifecycle: " + label); return false }
    func harness(stored: String? = old) -> (Model, MemoryTrustStore, LaunchLog) {
      let m = Model(defaults: testDefaults())
      m.testMode = true
      let store = MemoryTrustStore()
      store.value = stored
      m.trustStore = store
      m.screenOK = true
      m.viewOnly = true
      let log = LaunchLog()
      m.launcher = { @MainActor args in
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK)
        log.args.append(args)
        log.pipes.append(pipe)
        m.child = Process()
        m.input = pipe
      }
      return (m, store, log)
    }

    // App launch: one listener, trust key written right after launch, no second listener.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      guard log.args.count == 1, let args = log.args.first, args.contains("-panel"), args.contains("-pocket"),
        args.contains("-trusted"), m.trustedListening, m.child != nil, !m.pocket, m.qr == nil, !m.connected,
        drained(log.pipes[0]) == "trust \(old)\n"
      else { return bad("launch") }
      m.startTrustedListener()
      guard log.args.count == 1 else { return bad("second launch") }
      m.stop()
    }
    // Nothing to listen for: no T, private mode.
    do {
      let (m, _, log) = harness(stored: nil)
      m.startTrustedListener()
      guard log.args.isEmpty, !m.trustedListening else { return bad("no T") }
      let (p, _, plog) = harness()
      p.privateMode = true
      p.startTrustedListener()
      guard plog.args.isEmpty, !p.trustedListening else { return bad("private") }
    }
    // A session ends: listener comes back, carrying the last seen digest, and the old helper is gone.
    do {
      let (m, store, log) = harness()
      m.startTrustedListener()
      m.event("session trusted")
      guard m.connected, drained(log.pipes[0]) == "trust \(old)\nvisible\n" else { return bad("trusted session") }
      m.event("trust seen " + hex1)
      guard m.connected, m.trustedListening, log.args.count == 1 else { return bad("seen kept session") }
      m.event("session -")
      guard log.args.count == 2, !m.connected, m.trustedListening, m.child != nil, log.args[1].contains("-trusted"),
        isClosed(log.pipes[0]), drained(log.pipes[1]) == "trust \(old)\nseen \(hex1)\n", store.value == old
      else { return bad("relaunch after session end") }
      // The helper process exits: relaunch with the newest digest, and a stale exit does nothing.
      m.event("trust seen " + hex2)
      let first = m.child!
      m.helperExited(first)
      guard log.args.count == 3, m.trustedListening, m.child !== first,
        drained(log.pipes[2]) == "trust \(old)\nseen \(hex2)\n"
      else { return bad("relaunch after helper exit") }
      m.helperExited(first)
      guard log.args.count == 3 else { return bad("stale exit relaunched") }
      m.stop()
    }
    // End session from the Mac: only the session ends, listener restarts after.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      m.event("session trusted")
      guard m.connected else { return bad("end: connect") }
      m.endSession()
      guard !m.connected, log.args.count == 2, m.trustedListening, isClosed(log.pipes[0])
      else { return bad("endSession") }
      m.stop()
    }
    // Helper exits while nothing may listen: trustedListening resets and nothing relaunches.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      m.privateMode = true
      m.helperExited(m.child!)
      guard !m.trustedListening, m.child == nil, log.args.count == 1 else { return bad("exit while private") }
    }
    // Private sharing on stops the listener, off brings it back.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      m.privateSharing(true)
      guard !m.trustedListening, m.child == nil, log.args.count == 1, isClosed(log.pipes[0]) else { return bad("private on") }
      m.privateSharing(false)
      guard log.args.count == 2, m.trustedListening, m.child != nil else { return bad("private off") }
      m.stop()
    }
    // Menu closes without a pairing: listener returns. With a pairing pending it does not.
    do {
      let (m, _, log) = harness()
      m.popoverOpen = true
      m.dismissed()
      guard !m.popoverOpen, log.args.count == 1, m.trustedListening else { return bad("menu closed") }
      m.stop()
      let (q, _, qlog) = harness()
      q.pocket = true
      q.popoverOpen = true
      q.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      q.dismissed()
      guard qlog.args.isEmpty, !q.trustedListening, q.pocket else { return bad("menu closed mid pairing") }
      q.stop()
    }
    // Lock and sleep stop everything. Unlock and wake bring the listener back.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      m.screenDidLock()
      guard m.screenLocked, !m.trustedListening, m.child == nil, isClosed(log.pipes[0]) else { return bad("lock") }
      m.startTrustedListener()
      guard log.args.count == 1 else { return bad("listened while locked") }
      m.screenDidUnlock()
      guard !m.screenLocked, log.args.count == 2, m.trustedListening else { return bad("unlock") }
      m.event("session trusted")
      guard m.connected else { return bad("lock: connect") }
      m.screenDidLock()
      guard !m.connected, m.child == nil, !m.trustedListening, log.args.count == 2 else { return bad("lock ends session") }
    }
    // The QR flow takes over: the idle listener goes first, and the QR helper gets its own candidate T.
    do {
      let (m, store, log) = harness()
      m.startTrustedListener()
      m.popoverOpen = true
      m.startPocket()
      guard log.args.count == 2, isClosed(log.pipes[0]), !log.args[1].contains("-trusted"), log.args[1].contains("-pocket"),
        m.pocket, !m.trustedListening, let candidate = m.candidateTrust, candidate != old,
        candidate.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil,
        drained(log.pipes[1]) == "trust \(candidate)\n", store.value == old, store.saves == 0
      else { return bad("startPocket") }
      m.stop()
      guard store.value == old else { return bad("abandoned pairing") }
    }
    // No voice ready: fall back to view only, like the remote pairing path.
    do {
      let (m, _, log) = harness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.startTrustedListener()
      guard log.args.count == 1, log.args[0].contains("-no-voice"), !log.args[0].contains("-sync-voice"), m.viewOnly
      else { return bad("view only fallback") }
      m.stop()
    }
    // Forget stops the listener and it stays off.
    do {
      let (m, store, log) = harness()
      m.startTrustedListener()
      let p = m.child!
      m.forgetTrustedIPhone()
      m.helperExited(p)
      guard store.value == nil, log.args.count == 1, isClosed(log.pipes[0]), m.child == nil, !m.trustedListening
      else { return bad("forget") }
    }
    // Digests are only trusted from a trusted helper, and only when well formed.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      for junk in ["trust seen zzz", "trust seen " + hex1.uppercased(), "trust seen " + String(hex1.dropLast()),
        "trust seen " + hex1 + "0", "trust seen", "trust seen  " + hex1] {
        m.event(junk)
      }
      guard m.trustedListening, m.child != nil, log.args.count == 1 else { return bad("junk digest stopped helper") }
      m.helperExited(m.child!)
      guard log.args.count == 2, drained(log.pipes[1]) == "trust \(old)\n" else { return bad("junk digest stored") }
      m.stop()
      let (q, _, qlog) = harness()
      q.pocket = true
      q.event("trust seen " + hex1)
      q.stop()
      q.startTrustedListener()
      guard qlog.args.count == 1, drained(qlog.pipes[0]) == "trust \(old)\n" else { return bad("digest from QR helper") }
      q.stop()
    }
    // Live lock check: a stale "unlocked" flag cannot start or accept anything.
    do {
      let (m, _, log) = harness()
      m.lockProbe = { true }
      m.startTrustedListener()
      guard log.args.isEmpty, !m.trustedListening else { return bad("listened while the system says locked") }
      m.lockProbe = { false }
      m.startTrustedListener()
      guard log.args.count == 1, m.trustedListening else { return bad("probe unlocked") }
      m.lockProbe = { true }
      m.event("session trusted")
      guard !m.connected, m.child == nil, !m.trustedListening, drained(log.pipes[0]) == "trust \(old)\n"
      else { return bad("accepted a session while the system says locked") }
    }
    // trust revoked then exit: the exit may be handled before the line.
    do {
      let (m, store, log) = harness()
      m.startTrustedListener()
      let p = m.child!
      m.helperExited(p)
      guard log.args.count == 2, m.trustedListening else { return bad("relaunch after exit") }
      _ = m.take("trust revoked", from: p)
      guard store.value == nil, m.child == nil, !m.trustedListening, log.args.count == 2, isClosed(log.pipes[1])
      else { return bad("late revoke") }
      // A stranger's line or a second copy does nothing.
      store.value = old
      _ = m.take("trust revoked", from: p)
      guard store.value == old else { return bad("late revoke twice") }
      let (n, nstore, _) = harness()
      n.startTrustedListener()
      let q = n.child!
      n.stop()
      _ = n.take("trust revoked", from: q)
      guard nstore.value == old else { return bad("revoke from a stopped helper") }
    }
    // Forget cuts off every helper that holds or may hold T, including a code-paired session.
    do {
      let (m, store, _) = harness()
      m.child = Process()
      m.input = Pipe()
      m.pocket = true
      m.connected = true
      m.forgetTrustedIPhone()
      guard m.child == nil, !m.connected, !m.pocket, store.value == nil else { return bad("forget leaves session") }
      let (n, nstore, _) = harness()
      n.startTrustedListener()
      n.event("session trusted")
      n.forgetTrustedIPhone()
      guard n.child == nil, !n.connected, !n.trustedListening, nstore.value == nil else { return bad("forget leaves trusted session") }
    }
    // Remote pairing after the idle listener forced view only: the listener goes first and the QR starts.
    do {
      let (m, _, log) = harness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.startTrustedListener()
      guard m.viewOnly, log.args.count == 1 else { return bad("listener fallback") }
      RemotePair.handle("start", m)
      guard log.args.count == 2, m.pocket, m.remote, !m.trustedListening, !log.args[1].contains("-trusted"),
        isClosed(log.pipes[0])
      else { return bad("remote after view only listener") }
      // --remote-stop brings the listener back.
      RemotePair.handle("stop", m)
      guard log.args.count == 3, m.trustedListening, !m.pocket, !m.remote else { return bad("remote stop") }
      m.stop()
    }
    // A startPocket that cannot start restarts the listener when no menu is open.
    do {
      let (m, _, log) = harness()
      m.startTrustedListener()
      m.screenOK = false
      m.remote = true
      m.startPocket()
      m.screenOK = true
      guard log.args.count == 1 else { return bad("bail") }
      let (q, _, qlog) = harness()
      q.startTrustedListener()
      q.viewOnly = false
      q.skydiveOK = false
      q.driver = false
      q.popoverOpen = true
      q.startPocket()  // not ready: the setup screen shows, no listener under it
      guard qlog.args.count == 1, q.child == nil, !q.viewOnly else { return bad("menu open bail") }
      q.popoverOpen = false
      q.remote = true
      q.startPocket()
      guard qlog.args.count == 2, q.trustedListening, !q.remote else { return bad("listener after failed start") }
      q.stop()
    }
    // A code-paired helper whose phone stored T also reports revoke and digests; one that did not does not.
    do {
      let (m, store, _) = harness()
      m.popoverOpen = true
      m.startPocket()
      m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      m.event("verify phone")
      m.phoneDigits = "123456"
      m.approvePhone()
      m.event("session pocket")
      m.event("trust revoked")
      guard m.child == nil, store.value == old else { return bad("revoke without stored") }
      m.startPocket()
      m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      m.event("verify phone")
      m.phoneDigits = "123456"
      m.approvePhone()
      m.event("session pocket")
      m.event("trust stored")
      guard store.value != old else { return bad("stored") }
      m.event("trust seen " + hex1)
      m.event("trust revoked")
      guard m.child == nil, store.value == nil else { return bad("revoke from code-paired helper") }
    }
    // The live lock check: no session dictionary counts as locked, a missing key does not.
    guard Model.locked(from: nil), !Model.locked(from: [:]), Model.locked(from: ["CGSSessionScreenIsLocked": true]),
      !Model.locked(from: ["CGSSessionScreenIsLocked": false])
    else { return bad("lock dictionary") }
    // A failed write to the helper's stdin schedules a relaunch instead of leaving nothing listening.
    do {
      let (m, _, log) = harness()
      m.launcher = { @MainActor args in
        let pipe = Pipe()
        log.args.append(args)
        log.pipes.append(pipe)
        try? pipe.fileHandleForWriting.close()
        m.child = Process()
        m.input = pipe
      }
      m.startTrustedListener()
      guard m.child == nil, !m.trustedListening, m.trustedRestarts == 1 else { return bad("failed write") }
    }
    return true
  }

  // Simulated Accessibility states only. Never press a real mic in a build.
  private func testStopListening() -> Bool {
    var live = StopListening(starting: false)
    guard live.check(.stop) == .press else { return false }
    live.pressed(.stop)
    for _ in 0..<8 {
      guard live.check(.stop) == .wait else { return false }
    }
    guard live.check(nil) == .wait else { return false }
    for _ in 0..<3 { guard live.check(.start) == .wait else { return false } }
    guard live.check(.start) == .confirmed else { return false }
    var idle = StopListening(starting: false)
    for _ in 0..<8 { guard idle.check(.start) != .press else { return false } }
    var connecting = StopListening(starting: true)
    for _ in 0..<5 { guard connecting.check(.start) == .wait else { return false } }
    guard connecting.check(.pending) == .press else { return false }
    connecting.pressed(.pending)
    for _ in 0..<3 { guard connecting.check(.pending) == .wait else { return false } }
    guard connecting.check(.stop) == .press else { return false }
    connecting.pressed(.stop)
    for _ in 0..<3 { guard connecting.check(.start) == .wait else { return false } }
    guard connecting.check(.start) == .confirmed else { return false }
    var unavailable = StopListening(starting: false)
    for _ in 0..<34 { guard unavailable.check(nil) == .wait else { return false } }
    return testMicRelease()
  }
}

// MARK: Trusted iPhone follow-ups (spec items 1 to 5, 9, 12 of the mac-host track)
//
// APIs these tests assume, in Mac/:
//   protocol TrustStore: func clear() -> Bool   (true = the key is gone, or was never there)
//   KeychainTrustStore.deleteSucceeded(_ status: OSStatus) -> Bool   (errSecSuccess and errSecItemNotFound only)
//   Model.forgetSealer: (@MainActor (String) async -> Bool)?
//       Test seam for "Forget seals close=forgot into the T mailbox". forgetTrustedIPhone() calls it with T
//       BEFORE deleting T (T still stored at that moment), then deletes T whatever it returned. With no
//       sealer in testMode, nothing is sealed and the delete is synchronous (older tests rely on that).
//   A failed delete (clear() == false) keeps T, so hasTrustedIPhone stays true, sets
//       notice = "Couldn't forget this iPhone. Try again." and never relaunches the listener. The same for
//       `trust revoked`. A later successful forget clears that notice.
//   Model.displayProvider: (() -> [UInt32])?   replaces the real display list (nil = real). Never launch
//       a helper with an empty list: wait and retry (the retry uses displayDebounce too).
//   Model.displayDebounce: TimeInterval = 1.0
//   Model.displaysChanged()   what NSApplication.didChangeScreenParametersNotification calls
//   Model.driverProbe: (() -> Bool)?   replaces `Inputs.cable != nil` in connectBrowser. A set probe is
//       honored in testMode too (nil probe keeps today's testMode bypass).
//   Model.installer: (@MainActor () async -> MicrophoneSetup.Result)?   replaces MicrophoneSetup.install().
//       With it set, installDriver() skips the testMode, driver and needsRestart guards and never calls
//       refresh(); popoverOpen, child == nil, !installingMic and !viewOnly still apply.
//   Model.recheckTrustedMode()   idle listener that fell back to view only restarts in full mode once
//       readyForQR is true again (menu open, app activation and a slow timer call it). Reads the model's
//       skydiveOK/driver/accessOK as they are in testMode (no refresh()).
//   Model.traceSink: ((String) -> Void)?   every trace line goes here instead of os.Logger when set.
//       A line is a short text. It carries no link, key, digit, digest or other secret.
//   Model.helperStderr(_ line: String)   forwards lines starting with "trace " to traceSink, drops the rest.
//   stop() is told why. These callers record: endSession "user-end", forgetTrustedIPhone "forget",
//       screenDidLock "lock", pairWindowClosed "window-closed", codeExpired (nobody attending) "code-expired",
//       helperExited "helper-exit". The trace line for a stop contains "stop" and that reason.
//   `verify failed wrong|timeout|left` then helper exit shows the matching notice (see testVerifyNotices).
private func pump(_ seconds: Double) {
  RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

/// The apostrophe in a notice may be straight or curly.
private func straight(_ text: String) -> String { text.replacingOccurrences(of: "\u{2019}", with: "'") }

private func displaysArg(_ args: [String]) -> String? {
  guard let i = args.firstIndex(of: "-displays"), args.indices.contains(i + 1) else { return nil }
  return args[i + 1]
}

private let followupOld = String(repeating: "C", count: 43)

@MainActor private func followupHarness(stored: String? = followupOld, defaults: UserDefaults? = nil) -> (Model, MemoryTrustStore, LaunchLog) {
  let m = Model(defaults: defaults ?? testDefaults())
  m.testMode = true
  let store = MemoryTrustStore()
  store.value = stored
  m.trustStore = store
  m.screenOK = true
  m.viewOnly = true
  let log = LaunchLog()
  m.launcher = { @MainActor args in
    let pipe = Pipe()
    _ = fcntl(pipe.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK)
    log.args.append(args)
    log.pipes.append(pipe)
    m.child = Process()
    m.input = pipe
  }
  return (m, store, log)
}

@MainActor extension Model {
  private func testFollowups() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL trust follow-ups: " + label); return false }
    // Every block runs, so one run shows every failing behavior, not just the first.
    var passed = true
    func run(_ block: @MainActor () -> Bool) { if !block() { passed = false } }
    let old = followupOld
    let site = pairhopSite.absoluteString
    let forgetFailed = "Couldn't forget this iPhone. Try again."

    // Item 1: the Keychain delete result is honest.
    run {
      guard KeychainTrustStore.deleteSucceeded(errSecSuccess), KeychainTrustStore.deleteSucceeded(errSecItemNotFound),
        !KeychainTrustStore.deleteSucceeded(errSecInteractionNotAllowed), !KeychainTrustStore.deleteSucceeded(errSecAuthFailed),
        !KeychainTrustStore.deleteSucceeded(errSecNotAvailable), !KeychainTrustStore.deleteSucceeded(-1)
      else { return bad("keychain delete status") }
      return true
    }

    // Item 1: a Forget that cannot delete keeps the row, says so, and does not relaunch the listener.
    run {
      let (m, store, log) = followupHarness()
      m.startTrustedListener()
      guard log.args.count == 1 else { return bad("forget failure: launch") }
      store.failDelete = true
      m.forgetTrustedIPhone()
      pump(0.2)
      guard store.value == old, m.hasTrustedIPhone, straight(m.notice) == forgetFailed, log.args.count == 1
      else { return bad("failed forget looked successful") }
      store.failDelete = false
      m.forgetTrustedIPhone()
      pump(0.2)
      guard store.value == nil, !m.hasTrustedIPhone, !straight(m.notice).contains("forget this iPhone"),
        log.args.count == 1, m.child == nil, !m.trustedListening
      else { return bad("retry after failed forget") }
      return true
    }
    // Item 1: `trust revoked` whose delete fails keeps the row and the notice, with no relaunch.
    run {
      let (m, store, log) = followupHarness()
      m.startTrustedListener()
      store.failDelete = true
      m.event("trust revoked")
      pump(0.2)
      guard store.value == old, m.hasTrustedIPhone, straight(m.notice) == forgetFailed, log.args.count == 1,
        m.child == nil, !m.trustedListening
      else { return bad("failed revoke delete") }
      // The same when the exit was handled before the line arrived.
      let (n, nstore, nlog) = followupHarness()
      n.startTrustedListener()
      let p = n.child!
      n.helperExited(p)
      guard nlog.args.count == 2 else { return bad("revoke late: relaunch") }
      nstore.failDelete = true
      _ = n.take("trust revoked", from: p)
      pump(0.2)
      guard nstore.value == old, n.hasTrustedIPhone, straight(n.notice) == forgetFailed, nlog.args.count == 2, n.child == nil
      else { return bad("failed late revoke delete") }
      return true
    }

    // Item 2: Forget deletes T first, then seals forgot with the captured T; a failed write changes nothing.
    run {
      let (m, store, log) = followupHarness()
      var sealed: [String] = []
      var storedWhenSealed: [Bool] = []
      m.forgetSealer = { trust in
        sealed.append(trust)
        storedWhenSealed.append(store.value != nil)
        return true
      }
      // T is deleted first, so a quit during the notice cannot bring it back.
      m.startTrustedListener()
      m.forgetTrustedIPhone()
      pump(0.3)
      guard sealed == [old], storedWhenSealed == [false], store.value == nil, !m.hasTrustedIPhone, m.child == nil,
        !m.trustedListening, log.args.count == 1
      else { return bad("forget seals then deletes") }

      let (n, nstore, _) = followupHarness()
      var failedSeals = 0
      n.forgetSealer = { _ in failedSeals += 1; return false }
      n.forgetTrustedIPhone()
      pump(0.3)
      guard failedSeals == 1, nstore.value == nil, !n.hasTrustedIPhone else { return bad("forget when the write fails") }

      // Nothing to forget: nothing sealed.
      let (q, _, _) = followupHarness(stored: nil)
      var idleSeals = 0
      q.forgetSealer = { _ in idleSeals += 1; return true }
      q.forgetTrustedIPhone()
      pump(0.2)
      guard idleSeals == 0 else { return bad("sealed with no T") }

      // The seal worked but the delete fails: the row stays and says so.
      let (r, rstore, rlog) = followupHarness()
      r.forgetSealer = { _ in true }
      rstore.failDelete = true
      r.startTrustedListener()
      r.forgetTrustedIPhone()
      pump(0.3)
      guard rstore.value == old, r.hasTrustedIPhone, straight(r.notice) == forgetFailed, rlog.args.count == 1
      else { return bad("seal ok, delete failed") }
      return true
    }

    // Item 3: displays follow reconfiguration, debounced, idle only, never empty.
    run {
      let (m, _, log) = followupHarness()
      var shown: [UInt32] = [1, 2]
      m.displayProvider = { shown }
      m.displayDebounce = 0.15
      m.startTrustedListener()
      guard log.args.count == 1, displaysArg(log.args[0]) == "1,2" else { return bad("displays: first launch") }
      // Same set: nothing to do.
      m.displaysChanged()
      pump(0.5)
      guard log.args.count == 1, m.trustedListening else { return bad("displays: unchanged set restarted") }
      // A burst of notifications becomes one restart, after the debounce, with the new list.
      shown = [1, 2, 3]
      m.displaysChanged()
      m.displaysChanged()
      m.displaysChanged()
      pump(0.05)
      guard log.args.count == 1 else { return bad("displays: no debounce") }
      pump(0.6)
      guard log.args.count == 2, displaysArg(log.args[1]) == "1,2,3", log.args[1].contains("-trusted"), m.trustedListening,
        isClosed(log.pipes[0]), drained(log.pipes[1]) == "trust \(old)\n"
      else { return bad("displays: idle listener not restarted once with the new list") }
      // A connected session is left alone.
      m.event("session trusted")
      guard m.connected else { return bad("displays: connect") }
      let live = m.child
      shown = [9]
      m.displaysChanged()
      pump(0.5)
      guard m.connected, m.child === live, log.args.count == 2 else { return bad("displays: touched a connected session") }
      m.stop()
      return true
    }
    run {
      // Docked with the lid closed: never launch with an empty list, wait and retry.
      let (m, _, log) = followupHarness()
      var shown: [UInt32] = [1]
      m.displayProvider = { shown }
      m.displayDebounce = 0.1
      m.startTrustedListener()
      shown = []
      m.displaysChanged()
      pump(0.5)
      for args in log.args { guard let d = displaysArg(args), !d.isEmpty else { return bad("displays: empty list launched") } }
      shown = [5]
      m.displaysChanged()
      pump(0.5)
      guard let last = log.args.last, displaysArg(last) == "5", m.trustedListening, m.child != nil
      else { return bad("displays: no relaunch once a display came back") }
      m.stop()
      // No display at app launch: no launch, then the retry finds one without another notification.
      let (q, _, qlog) = followupHarness()
      var qshown: [UInt32] = []
      q.displayProvider = { qshown }
      q.displayDebounce = 0.1
      q.startTrustedListener()
      guard qlog.args.isEmpty, !q.trustedListening else { return bad("displays: launched with none") }
      qshown = [4]
      pump(0.6)
      guard qlog.args.count == 1, displaysArg(qlog.args[0]) == "4", q.trustedListening else { return bad("displays: retry") }
      q.stop()
      return true
    }

    // Item 4: a browser voice link with no microphone driver puts the listener back.
    run {
      let (m, _, log) = followupHarness()
      m.startTrustedListener()
      m.driverProbe = { false }
      m.connectBrowser(URL(string: "pocketdive-voice://connect/#" + String(repeating: "ab", count: 32))!)
      guard !m.browser, log.args.count == 2, log.args[1].contains("-trusted"), m.trustedListening, m.child != nil,
        isClosed(log.pipes[0])
      else { return bad("listener not restarted after connectBrowser without a mic") }
      m.stop()
      // With a driver the browser session runs as before.
      let (n, _, nlog) = followupHarness()
      n.startTrustedListener()
      n.driverProbe = { true }
      n.connectBrowser(URL(string: "pocketdive-voice://connect/#" + String(repeating: "ab", count: 32))!)
      guard n.browser, nlog.args.count == 2, nlog.args[1].contains("-web-voice"), !n.trustedListening
      else { return bad("browser voice with a driver") }
      n.stop()
      return true
    }
    // Item 4: a mic install that ends with the menu closed puts the listener back, whatever the result.
    for result in [MicrophoneSetup.Result.installed, .failed, .cancelled] {
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.driver = false
      m.popoverOpen = true
      var release: CheckedContinuation<Void, Never>?
      m.installer = {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in release = c }
        return result
      }
      m.installDriver()
      pump(0.1)
      guard m.installingMic, release != nil else { return bad("install did not start (\(result))") }
      m.dismissed()  // the menu closes while the installer works
      guard log.args.isEmpty, !m.trustedListening else { return bad("listener under an install (\(result))") }
      release?.resume()
      pump(0.4)
      guard !m.installingMic, log.args.count == 1, log.args[0].contains("-trusted"), m.trustedListening, m.child != nil
      else { return bad("listener not restarted after the install (\(result))") }
      m.stop()
      return true
    }
    }

    // Item 5: a view-only fallback goes back to full mode when Skydive is available.
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.startTrustedListener()
      guard m.viewOnly, log.args.count == 1, log.args[0].contains("-no-voice") else { return bad("mode: fallback") }
      // Nothing changed: no restart, no loop.
      m.recheckTrustedMode()
      m.recheckTrustedMode()
      pump(0.1)
      guard log.args.count == 1, m.trustedListening else { return bad("mode: restarted while still not ready") }
      m.skydiveOK = true
      m.driver = true
      m.accessOK = true
      m.recheckTrustedMode()
      guard log.args.count == 2, !log.args[1].contains("-no-voice"), log.args[1].contains("-sync-voice") == m.autoListen,
        log.args[1].contains("-trusted"), !m.viewOnly, m.trustedListening, isClosed(log.pipes[0]),
        drained(log.pipes[1]) == "trust \(old)\n"
      else { return bad("mode: idle listener did not restart in full mode") }
      m.recheckTrustedMode()
      m.recheckTrustedMode()
      guard log.args.count == 2 else { return bad("mode: looped") }
      m.stop()
      // A connected session is left alone.
      let (c, _, clog) = followupHarness()
      c.viewOnly = false
      c.skydiveOK = false
      c.driver = false
      c.startTrustedListener()
      c.event("session trusted")
      c.skydiveOK = true
      c.driver = true
      c.accessOK = true
      c.recheckTrustedMode()
      guard c.connected, clog.args.count == 1 else { return bad("mode: touched a connected session") }
      c.stop()
      // View only chosen by the person stays view only.
      let (v, _, vlog) = followupHarness()
      v.viewOnly = true
      v.skydiveOK = true
      v.driver = true
      v.accessOK = true
      v.startTrustedListener()
      v.recheckTrustedMode()
      guard vlog.args.count == 1, v.viewOnly else { return bad("mode: overrode the person's choice") }
      v.stop()
      return true
    }

    // Review fix 1: a delete that failed leaves forgetPending set. No event relaunches the listener with the forgotten T.
    run {
      let (m, store, log) = followupHarness()
      var shown: [UInt32] = [1]
      m.displayProvider = { shown }
      m.displayDebounce = 0.05
      m.startTrustedListener()
      store.failDelete = true
      m.event("trust revoked")
      pump(0.1)
      guard m.forgetPending, m.hasTrustedIPhone, log.args.count == 1, !m.shouldListenTrusted else { return bad("pending: set") }
      m.screenDidLock()
      m.screenDidUnlock()
      m.endSession()
      m.codeExpired()
      m.displaysChanged()
      shown = [1, 2]
      m.displaysChanged()
      pump(0.4)
      m.startTrustedListener()
      guard log.args.count == 1, m.child == nil, !m.trustedListening, straight(m.notice) == forgetFailed
      else { return bad("pending: a listener came back with the forgotten T") }
      // The notice survives a pairing starting.
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, log.args.count == 2, !log.args[1].contains("-trusted"), straight(m.notice) == forgetFailed
      else { return bad("pending: notice lost when a pairing opens") }
      m.popoverOpen = false
      m.stop()
      // A successful Forget clears it.
      store.failDelete = false
      m.forgetTrustedIPhone()
      pump(0.2)
      guard !m.forgetPending, store.value == nil, !m.hasTrustedIPhone, !straight(m.notice).contains("forget this iPhone")
      else { return bad("pending: not cleared by a successful forget") }
      // The same from a failed Forget button press.
      let (n, nstore, nlog) = followupHarness()
      n.startTrustedListener()
      nstore.failDelete = true
      n.forgetTrustedIPhone()
      pump(0.2)
      guard n.forgetPending else { return bad("pending: failed forget did not set it") }
      n.screenDidUnlock()
      n.endSession()
      guard nlog.args.count == 1, n.child == nil else { return bad("pending: relaunch after failed forget") }
      return true
    }

    // Review fix 2: the display wait gives up, a later display change starts the listener again.
    run {
      let (m, _, log) = followupHarness()
      var shown: [UInt32] = []
      m.displayProvider = { shown }
      m.displayDebounce = 0.02
      m.displayRetryCap = 3
      m.startTrustedListener()
      pump(0.4)
      guard log.args.isEmpty, !m.trustedListening else { return bad("display cap: launched with none") }
      shown = [1]
      pump(0.2)
      guard log.args.isEmpty else { return bad("display cap: the wait did not give up") }
      m.displaysChanged()
      pump(0.3)
      guard log.args.count == 1, displaysArg(log.args[0]) == "1", m.trustedListening
      else { return bad("display cap: no listener after a display change") }
      m.stop()
      return true
    }

    // Review fixes 4 and 5: no per-packet lines in the trace, no digit runs forwarded from the helper.
    run {
      let (m, _, _) = followupHarness()
      var lines: [String] = []
      m.traceSink = { lines.append($0) }
      m.startTrustedListener()
      m.event("session trusted")
      let mark = lines.count
      m.event("peak 12")
      m.event("photo 1")
      m.event("delay 40")
      guard lines.count == mark else { return bad("trace: noisy lines traced") }
      m.event("verify failed wrong")
      guard lines.count == mark + 1, lines.last == "line verify failed wrong" else { return bad("trace: verify line") }
      guard PairingTrace.helperLine("trace code 123456 sent") == nil, PairingTrace.helperLine("trace n=1234567") == nil,
        PairingTrace.helperLine("trace wake accepted 12345 ok") == "helper wake accepted 12345 ok",
        PairingTrace.lineKind("error forget") == "error"
      else { return bad("trace: helper digit filter") }
      m.stop()
      return true
    }

    // Item 9: the trace names launches, line kinds and the reason for every stop, and carries no secret.
    run {
      let (m, _, log) = followupHarness()
      var lines: [String] = []
      m.traceSink = { lines.append($0) }
      func fresh(_ from: Int) -> [String] { Array(lines.dropFirst(from)) }
      func has(_ from: Int, _ words: String...) -> Bool {
        fresh(from).contains { line in words.allSatisfy { line.lowercased().contains($0) } }
      }
      var mark = lines.count
      m.startTrustedListener()
      guard has(mark, "launch", "trusted") else { return bad("trace: trusted launch") }
      m.event("session trusted")
      guard has(mark, "session") else { return bad("trace: session line kind") }
      let hex1 = String(repeating: "ab", count: 32)
      mark = lines.count
      m.event("trust seen " + hex1)
      guard has(mark, "trust") else { return bad("trace: trust line kind") }
      m.event("session -")
      mark = lines.count
      m.popoverOpen = true
      m.startPocket()
      guard has(mark, "launch", "pocket"), let candidate = m.candidateTrust else { return bad("trace: pocket launch") }
      let linkKey = String(repeating: "B", count: 43)
      m.event("pocket " + site + "/#pocket=" + linkKey)
      m.event("verify phone")
      guard has(mark, "verify") else { return bad("trace: verify line kind") }
      mark = lines.count
      m.phoneDigits = "123456"
      m.approvePhone()
      guard has(mark, "approv") else { return bad("trace: approval submit") }
      m.event("session pocket")
      m.event("trust stored")
      m.event("error pair")
      guard has(mark, "error") else { return bad("trace: error line kind") }
      mark = lines.count
      m.dismissed()
      guard has(mark, "popover") || has(mark, "menu") else { return bad("trace: popover close") }
      m.displayProvider = { [1, 2, 3] }
      m.displayDebounce = 0.05
      mark = lines.count
      m.displaysChanged()
      guard has(mark, "display") else { return bad("trace: display change") }
      pump(0.2)
      m.stop()
      m.event("trust revoked")
      // Helper stderr: only "trace " lines are forwarded.
      mark = lines.count
      m.helperStderr("trace wake accepted")
      m.helperStderr("fatal error: key=" + linkKey)
      m.helperStderr("pocket " + site + "/#pocket=" + linkKey)
      guard fresh(mark).count == 1, has(mark, "wake accepted"), !has(mark, "fatal") else { return bad("trace: helper stderr") }
      // Nothing secret anywhere.
      let secrets = [old, candidate, linkKey, hex1, "123456", "#pocket="]
      let token = try! NSRegularExpression(pattern: "[A-Za-z0-9_+/=-]{32,}")
      for line in lines {
        for secret in secrets where line.contains(secret) { return bad("trace leaks a secret: \(line)") }
        if token.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
          return bad("trace has a key-like token: \(line)")
        }
      }
      _ = log
      return true
    }
    // Item 9: every stop says why.
    run {
      @MainActor func reason(_ expected: String, _ label: String, _ act: (Model, Process) -> Void) -> Bool {
        let (m, _, _) = followupHarness()
        var lines: [String] = []
        m.traceSink = { lines.append($0) }
        m.startTrustedListener()
        guard let p = m.child else { return false }
        let mark = lines.count
        act(m, p)
        pump(0.1)
        let ok = lines.dropFirst(mark).contains { $0.contains("stop") && $0.contains(expected) }
        if !ok { print("FAIL trust follow-ups: stop reason \(label): \(lines.dropFirst(mark))") }
        m.stop()
        return ok
      }
      guard reason("user-end", "end session", { m, _ in m.endSession() }),
        reason("forget", "forget", { m, _ in m.forgetTrustedIPhone() }),
        reason("lock", "lock", { m, _ in m.screenDidLock() }),
        reason("helper-exit", "helper exit", { m, p in m.helperExited(p) })
      else { return false }
      // A pairing window closed, and a code that ran out with nobody looking.
      let (w, _, _) = followupHarness()
      var wl: [String] = []
      w.traceSink = { wl.append($0) }
      w.popoverOpen = true
      w.startPocket()
      w.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      w.poppedOut = true
      w.pairWindowClosed()
      guard wl.contains(where: { $0.contains("stop") && $0.contains("window-closed") }) else { return bad("stop reason window-closed") }
      let (x, _, _) = followupHarness()
      var xl: [String] = []
      x.traceSink = { xl.append($0) }
      x.popoverOpen = true
      x.startPocket()
      x.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      x.popoverOpen = false
      x.codeExpired()
      guard xl.contains(where: { $0.contains("stop") && $0.contains("code-expired") }) else { return bad("stop reason code-expired") }
      x.stop()
      return true
    }

    // Item 12: why verification failed, and what the Mac says about it.
    run {
      let wrong = "That code didn't match. Scan a new code to try again."
      let timeout = "Took too long to enter the code. Scan a new code to try again."
      let left = "Your iPhone disconnected before the code was entered. Scan a new code to try again."
      let generic = "The code didn't match or pairing expired. Scan a new code to try again."
      @MainActor func scenario(_ reason: String?, digits: Bool) -> (String, Model)? {
        let (m, _, _) = followupHarness()
        m.popoverOpen = true
        m.startPocket()
        guard m.pocket, let p = m.child else { return nil }
        m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
        m.event("verify phone")
        if digits {
          m.phoneDigits = "123456"
          m.approvePhone()
        }
        if let reason { m.event("verify failed " + reason) }
        m.helperExited(p)
        return (straight(m.notice), m)
      }
      guard let a = scenario("wrong", digits: true), a.0 == wrong else { return bad("verify notice: wrong") }
      guard let b = scenario("timeout", digits: false), b.0 == timeout else { return bad("verify notice: timeout") }
      guard let c = scenario("left", digits: false), c.0 == left else { return bad("verify notice: left") }
      guard let d = scenario("left", digits: true), d.0 == left else { return bad("verify notice: left after digits") }
      guard let e = scenario("timeout", digits: true), e.0 == timeout else { return bad("verify notice: timeout after digits") }
      // Without a reason the old generic notice stays.
      guard let f = scenario(nil, digits: true), f.0 == generic else { return bad("verify notice: no reason arrived") }
      guard let g = scenario(nil, digits: false), g.0 == generic else { return bad("verify notice: no reason, no digits") }
      // The helper prints the reason and exits: the exit may be handled before the line is read.
      for (reason, text) in [("timeout", timeout), ("wrong", wrong), ("left", left)] {
        let (m, _, _) = followupHarness()
        m.popoverOpen = true
        m.startPocket()
        guard m.pocket, let p = m.child else { return bad("late verify reason: start (\(reason))") }
        m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
        m.event("verify phone")
        if reason == "wrong" {
          m.phoneDigits = "123456"
          m.approvePhone()
        }
        m.helperExited(p)
        _ = m.take("verify failed " + reason, from: p)
        guard straight(m.notice) == text else { return bad("late verify reason: \(reason): \(m.notice)") }
        m.stop()
      }
      // A reason from one attempt never colours the next one that ends without a reason.
      do {
        let (m, _, _) = followupHarness()
        m.popoverOpen = true
        m.startPocket()
        guard m.pocket, let p1 = m.child else { return bad("stale reason: first start") }
        m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
        m.event("verify phone")
        m.phoneDigits = "123456"
        m.approvePhone()
        m.event("verify failed wrong")
        m.helperExited(p1)
        guard straight(m.notice) == wrong else { return bad("stale reason: first attempt") }
        m.popoverOpen = true
        m.startPocket()
        guard m.pocket, let p2 = m.child, p2 !== p1 else { return bad("stale reason: second start") }
        m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
        m.event("verify phone")
        m.helperExited(p2)
        guard straight(m.notice) == generic else { return bad("stale reason leaked into the next attempt: \(m.notice)") }
        m.stop()
      }
      // A phone that never reached the digits and a helper that dies: not a reason notice.
      for (_, m) in [a, b, c, d, e, f, g] { m.stop() }
      return true
    }
    // Gate S2: Forget deletes T first. An app that quits while the notice is sealed has already forgotten.
    run {
      let (m, store, _) = followupHarness()
      m.forgetSealer = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return false
      }
      m.startTrustedListener()
      m.forgetTrustedIPhone()
      _ = m.quit {}
      guard store.value == nil, !m.hasTrustedIPhone else { return bad("forget: T survived a quit during sealing") }
      return true
    }
    // Gate S2: a slow Forget never deletes the key of an iPhone paired meanwhile.
    run {
      let (m, store, _) = followupHarness()
      var sealed: [String] = []
      var resume: CheckedContinuation<Bool, Never>?
      m.forgetSealer = { trust in
        sealed.append(trust)
        return await withCheckedContinuation { resume = $0 }
      }
      m.startTrustedListener()
      m.forgetTrustedIPhone()
      pump(0.1)
      guard resume != nil, sealed == [old], store.value == nil else { return bad("slow forget: setup") }
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, let candidate = m.candidateTrust else { return bad("slow forget: no pairing") }
      m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      m.event("verify phone")
      m.phoneDigits = "123456"
      m.approvePhone()
      m.event("session pocket")
      m.event("trust stored")
      guard store.value == candidate else { return bad("slow forget: new trust not stored") }
      resume?.resume(returning: true)
      pump(0.2)
      guard store.value == candidate, m.hasTrustedIPhone, !m.forgetPending else { return bad("slow forget deleted the new key") }
      m.stop()
      return true
    }
    // Gate S2: forgetPending survives a relaunch (same defaults), and a launch retries the delete.
    run {
      let d = testDefaults("pending")
      let (m, store, _) = followupHarness(defaults: d)
      store.failDelete = true
      m.forgetTrustedIPhone()
      guard m.forgetPending, store.value == old else { return bad("pending persist: not set") }
      let (n, nstore, nlog) = followupHarness(defaults: d)
      guard n.forgetPending, n.hasTrustedIPhone, !n.shouldListenTrusted else { return bad("pending persist: lost across a relaunch") }
      n.startTrustedListener()
      guard nlog.args.isEmpty, n.child == nil else { return bad("pending persist: listener started after a relaunch") }
      // Control: a fresh preferences suite has no flag and listens.
      let (c, _, _) = followupHarness()
      guard c.shouldListenTrusted else { return bad("pending persist: control") }
      // The launch retry: still failing keeps the flag and the notice; working clears both.
      nstore.failDelete = true
      n.resumePendingForget()
      guard n.forgetPending, straight(n.notice) == forgetFailed else { return bad("pending persist: retry that fails") }
      nstore.failDelete = false
      n.resumePendingForget()
      guard !n.forgetPending, nstore.value == nil, n.notice.isEmpty else { return bad("pending persist: retry that works") }
      let (o, _, _) = followupHarness(defaults: d)
      guard !o.forgetPending else { return bad("pending persist: not cleared in defaults") }
      return true
    }
    // Gate S2: a new T stored clears the persisted flag.
    run {
      let d = testDefaults("pendingnew")
      d.set(true, forKey: Model.forgetPendingKey)
      let (m, store, _) = followupHarness(stored: nil, defaults: d)
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, let candidate = m.candidateTrust else { return bad("pending new: no pairing") }
      m.event("pocket " + site + "/#pocket=" + String(repeating: "B", count: 43))
      m.event("verify phone")
      m.phoneDigits = "123456"
      m.approvePhone()
      m.event("session pocket")
      m.event("trust stored")
      guard store.value == candidate, !m.forgetPending, !d.bool(forKey: Model.forgetPendingKey)
      else { return bad("pending new: flag not cleared by a new trust") }
      m.stop()
      return true
    }
    // Gate S2: the helper's own timing lines pass the digit filter; a bare code does not.
    run {
      guard PairingTrace.helperLine("trace negotiate failed after 120001ms: pairing-failed")
        == "helper negotiate failed after 120001ms: pairing-failed",
        PairingTrace.helperLine("trace negotiated after 99000ms") != nil,
        PairingTrace.helperLine("trace launch mode=trusted pid=1234567 displays=1") != nil,
        PairingTrace.helperLine("trace code 123456") == nil,
        PairingTrace.helperLine("trace 123456") == nil,
        PairingTrace.helperLine("trace n=1234567ms") != nil,
        PairingTrace.helperLine("trace after 1234567 ms") == nil,
        PairingTrace.helperLine("trace after 120001ms code 654321") == nil,
        PairingTrace.helperLine("trace after 120001ms pid=1 x 1234567ms 123456ms7") == nil
      else { return bad("trace: duration lines") }
      return true
    }
    // Gate S2: after a wake was accepted (`trust seen`) the listener is busy until the session or exit.
    run {
      let (m, _, log) = followupHarness()
      var shown: [UInt32] = [1]
      m.displayProvider = { shown }
      m.displayDebounce = 0.05
      m.startTrustedListener()
      let live = m.child
      m.event("trust seen " + String(repeating: "ab", count: 32))
      shown = [1, 2]
      m.displaysChanged()
      pump(0.4)
      guard m.child === live, log.args.count == 1, m.trustedListening else { return bad("busy: display change killed a handshake") }
      // The connect finishes: still untouched.
      m.event("session trusted")
      pump(0.2)
      guard m.child === live, log.args.count == 1, m.connected else { return bad("busy: connected session touched") }
      m.stop()
      // A mode re-check does not restart a listener in the middle of a handshake either.
      let (v, _, vlog) = followupHarness()
      v.viewOnly = false
      v.skydiveOK = false
      v.driver = false
      v.startTrustedListener()
      let vlive = v.child
      v.event("trust seen " + String(repeating: "cd", count: 32))
      v.skydiveOK = true
      v.driver = true
      v.accessOK = true
      v.recheckTrustedMode()
      guard v.child === vlive, vlog.args.count == 1 else { return bad("busy: mode re-check killed a handshake") }
      // Control: with no wake the same change restarts the listener.
      let (c, _, clog) = followupHarness()
      var cshown: [UInt32] = [1]
      c.displayProvider = { cshown }
      c.displayDebounce = 0.05
      c.startTrustedListener()
      cshown = [1, 2]
      c.displaysChanged()
      pump(0.4)
      guard clog.args.count == 2 else { return bad("busy: control did not restart") }
      c.stop()
      v.stop()
      return true
    }
    return passed
  }
}

// MARK: - The Mac shows the code, the iPhone enters it
//
// APIs these tests require in Mac/ (a new Mac/PairCode.swift and Model changes):
//
//   enum PairCode {
//     static func display(_ digits: String) -> String   // "123456" -> "123-456"; "" unless exactly six ASCII digits
//     static func digits(_ raw: String) -> String       // ASCII 0-9 only, first six kept (paste with hyphen, spaces, text)
//     static func field(_ raw: String) -> String        // digits(raw) with a hyphen after the 3rd digit, but only once a 4th exists
//     static func isComplete(_ raw: String) -> Bool     // digits(raw) has six digits
//   }
//   Model (all internal, readable by tests):
//     @Published var pairCode: String?    // the six digits from the helper's `code NNNNNN` pipe event. Set only while
//                                         // `pocket` and only for exactly six ASCII digits. A later `code` replaces it.
//                                         // Cleared by stop(), by `verify phone` (old phone: the field replaces it),
//                                         // and by `session pocket`.
//     var pairCodeText: String            // PairCode.display(pairCode), "" when none
//     var showsPairCode: Bool             // pocket && !connected && !verifyingPhone && pairCode != nil && a QR was
//                                         // made. It stays true after `pairing 1` hides the QR, so the person can still
//                                         // read the code while the phone connects.
//     var codeEntry: Bool                 // `verify entry` was printed: the phone is entering the code on its side.
//                                         // It does not set verifyingPhone, does not stop the helper, resets in stop().
//                                         // `session pocket` is accepted after `submitted` (legacy) OR codeEntry.
//     var phoneField: String { get set }  // legacy field text. get: PairCode.field(phoneDigits). set: phoneDigits =
//                                         // PairCode.digits(newValue).
//     func submitPhoneField()             // Enter in the legacy field: approvePhone() only when canApprove (six digits).
//   Helper lines `code ...` are parsed by the Model and never reach the trace sink or os.Logger. The code event is a
//   pipe event, not a `trace ` line, so PairingTrace.helperLine already drops it; the Model must not trace its value.

@MainActor extension Model {
  fileprivate func testPairCode() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL pair code: " + label); return false }
    var passed = true
    func run(_ block: @MainActor () -> Bool) { if !block() { passed = false } }
    let site = pairhopSite.absoluteString
    let link = site + "/#pocket=" + String(repeating: "D", count: 43)

    // Formatting: what the menu shows and what the legacy field accepts.
    run {
      let display: [(String, String)] = [
        ("123456", "123-456"), ("000123", "000-123"), ("730915", "730-915"),
        ("", ""), ("12345", ""), ("1234567", ""), ("12345a", ""), ("123-456", ""), ("１２３４５６", ""),
      ]
      for (input, want) in display where PairCode.display(input) != want {
        return bad("display(\(input)) = \(PairCode.display(input)), want \(want)")
      }
      let field: [(String, String)] = [
        ("", ""), ("1", "1"), ("12", "12"), ("123", "123"), ("1234", "123-4"), ("12345", "123-45"),
        ("123456", "123-456"), ("1234567", "123-456"), ("123456789", "123-456"),
        // pastes: with or without the hyphen, with spaces, with other text around it
        ("123-456", "123-456"), ("123 456", "123-456"), (" 123456 ", "123-456"), ("123456\n", "123-456"),
        ("12-3456", "123-456"), ("1 2 3 4 5 6", "123-456"), ("Code: 123-456", "123-456"), ("123-45", "123-45"),
        // the hyphen alone never traps the cursor: deleting the digit after it leaves "123"
        ("123-", "123"), ("-", ""), ("abc", ""), ("abc12d3", "123"),
        // only ASCII digits: full-width and other scripts are dropped
        ("１２３４５６", ""), ("١٢٣٤٥٦", ""), ("12３456", "124-56"),
      ]
      for (input, want) in field where PairCode.field(input) != want {
        return bad("field(\(input.debugDescription)) = \(PairCode.field(input).debugDescription), want \(want)")
      }
      for input in ["", "1", "1234", "123-456", "123 456", "1234567", "Code: 12-3456"] {
        let once = PairCode.field(input)
        guard PairCode.field(once) == once else { return bad("field is not stable for \(input.debugDescription)") }
      }
      guard PairCode.digits("123-456") == "123456", PairCode.digits(" 12 34-56 78") == "123456",
        PairCode.digits("１２３") == "", PairCode.digits("") == ""
      else { return bad("digits") }
      guard PairCode.isComplete("123456"), PairCode.isComplete("123-456"), PairCode.isComplete(" 123 456 "),
        PairCode.isComplete("1234567"), !PairCode.isComplete("12345"), !PairCode.isComplete("123-45"),
        !PairCode.isComplete(""), !PairCode.isComplete("12345a")
      else { return bad("isComplete") }
      return true
    }

    // New phone: the code stays on screen from the QR until the session starts, the helper keeps running.
    run {
      let (m, _, log) = followupHarness()
      var lines: [String] = []
      m.traceSink = { lines.append($0) }
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, log.args.count == 1, let child = m.child else { return bad("entry: start") }
      guard m.pairCode == nil, !m.showsPairCode, m.pairCodeText.isEmpty, !m.codeEntry else { return bad("entry: code before the helper sent one") }
      m.event("code 730915")
      m.event("pocket " + link)
      guard m.pairCode == "730915", m.pairCodeText == "730-915", m.qr != nil, m.showsPairCode
      else { return bad("entry: code with the QR") }
      m.event("pairing 1")
      guard m.qr == nil, m.pairing, m.showsPairCode, m.pairCodeText == "730-915"
      else { return bad("entry: the code must stay readable after the phone said hello") }
      m.event("verify entry")
      guard m.pocket, m.child === child, m.codeEntry, !m.verifyingPhone, m.showsPairCode, !m.canApprove, log.args.count == 1
      else { return bad("entry: verify entry must keep the code and the helper") }
      m.event("session pocket")
      guard m.connected, m.pocket, m.child === child, m.pairCode == nil, !m.showsPairCode, m.pairCodeText.isEmpty
      else { return bad("entry: session pocket must connect and clear the code") }
      for line in lines where line.contains("730915") || line.contains("730-915") {
        return bad("entry: the trace carries the code: \(line)")
      }
      m.stop()
      guard m.pairCode == nil, !m.codeEntry, !m.showsPairCode else { return bad("entry: stop must clear the code and the entry state") }
      return true
    }

    // A fresh QR is a fresh code. The old one never lingers.
    run {
      let (m, _, _) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      m.event("code 111222")
      m.event("pocket " + link)
      m.event("code 333444")
      m.event("pocket " + link)
      guard m.pairCode == "333444", m.pairCodeText == "333-444" else { return bad("rotate: newest code wins") }
      m.startPocket()  // "New code"
      guard m.pocket, m.pairCode == nil, !m.showsPairCode else { return bad("rotate: a new pairing starts with no code") }
      m.stop()
      return true
    }

    // Fail closed: only exactly six ASCII digits, only while pairing.
    run {
      let (m, _, _) = followupHarness()
      m.event("code 123456")
      guard m.pairCode == nil, !m.showsPairCode else { return bad("invalid: code without a pairing") }
      m.popoverOpen = true
      m.startPocket()
      for line in ["code 12345", "code 1234567", "code abcdef", "code 123 456", "code 123-456", "code ", "code １２３４５６", "code 12345a"] {
        m.event(line)
        guard m.pairCode == nil, m.pocket else { return bad("invalid: accepted or stopped on \(line.debugDescription)") }
      }
      m.stop()
      return true
    }

    // The code event is never traced or logged, whatever path it takes.
    run {
      let (m, _, _) = followupHarness()
      var lines: [String] = []
      m.traceSink = { lines.append($0) }
      m.popoverOpen = true
      m.startPocket()
      m.event("code 482916")
      m.helperStderr("code 482916")
      m.helperStderr("trace code 482916")
      m.helperStderr("trace verify code=482916")
      m.event("pocket " + link)
      m.event("verify phone")
      m.stop()
      for line in lines where line.contains("482916") || line.contains("482-916") {
        return bad("the digits reached the trace: \(line)")
      }
      guard PairingTrace.helperLine("code 482916") == nil, PairingTrace.helperLine("trace code 482916") == nil,
        PairingTrace.helperLine("trace verify mode=entry") == "helper verify mode=entry",
        PairingTrace.helperLine("trace verify mode=legacy") == "helper verify mode=legacy",
        PairingTrace.helperLine("trace verify ok after 4200ms") != nil
      else { return bad("trace filter: verify mode lines pass, digits do not") }
      return true
    }

    // Old phone (no entry flag): the helper sends `verify phone`, the field replaces the code.
    run {
      let (m, _, log) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, let pipe = log.pipes.first else { return bad("legacy: start") }
      _ = drained(pipe)  // the trust line startPocket wrote
      m.event("code 730915")
      m.event("pocket " + link)
      m.event("pairing 1")
      m.event("verify phone")
      guard m.verifyingPhone, m.pairCode == nil, !m.showsPairCode, !m.codeEntry, m.pairCodeText.isEmpty
      else { return bad("legacy: verify phone must swap the code for the field") }
      // Typing: the hyphen appears after the third digit, on its own.
      let typing: [(String, String)] = [("1", "1"), ("12", "12"), ("123", "123"), ("1234", "123-4"), ("12345", "123-45")]
      for (typed, shown) in typing {
        m.phoneField = typed
        guard m.phoneField == shown, m.phoneDigits == typed else { return bad("legacy: typing \(typed) shows \(m.phoneField)") }
      }
      // Enter with five digits does nothing.
      m.submitPhoneField()
      guard m.verifyingPhone, !m.canApprove, drained(pipe).isEmpty, m.phoneDigits == "12345"
      else { return bad("legacy: Enter with five digits must not submit") }
      // Paste: with the hyphen, with spaces, with extra text, too long.
      for pasted in ["123-456", "123456", " 123 456 ", "Code: 123-456", "123-4567"] {
        m.phoneField = pasted
        guard m.phoneDigits == "123456", m.phoneField == "123-456", m.canApprove else { return bad("legacy: paste \(pasted.debugDescription)") }
      }
      m.phoneField = "999-999"
      m.phoneField = ""
      guard m.phoneDigits.isEmpty, m.phoneField.isEmpty, !m.canApprove else { return bad("legacy: clearing the field") }
      m.phoneField = "123-456"
      m.submitPhoneField()
      guard drained(pipe) == "allow 123456\n" else { return bad("legacy: Enter with six digits must write `allow 123456`") }
      guard m.phoneDigits.isEmpty, !m.verifyingPhone else { return bad("legacy: submit state") }
      m.event("session pocket")
      guard m.connected else { return bad("legacy: approved session must connect") }
      m.stop()
      return true
    }

    // Without an approval of either kind, `session pocket` is still refused.
    run {
      let (m, _, _) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      m.event("code 730915")
      m.event("pocket " + link)
      m.event("pairing 1")
      m.event("session pocket")
      guard !m.connected, !m.pocket, m.pairCode == nil else { return bad("unverified: session pocket must stop the pairing") }
      return true
    }
    run {
      // The entry state does not survive into the next attempt.
      let (m, _, _) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      m.event("code 730915")
      m.event("pocket " + link)
      m.event("verify entry")
      m.startPocket()
      m.event("code 555666")
      m.event("pocket " + link)
      m.event("session pocket")
      guard !m.connected, !m.codeEntry else { return bad("entry state leaked into the next pairing") }
      m.stop()
      return true
    }

    // Wrong code: the helper says so, exits, and the menu says what happened.
    run {
      let wrong = "That code didn't match. Scan a new code to try again."
      let (m, _, _) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      guard m.pocket, let p = m.child else { return bad("wrong code: start") }
      m.event("code 730915")
      m.event("pocket " + link)
      m.event("pairing 1")
      m.event("verify entry")
      m.event("verify failed wrong")
      m.helperExited(p)
      guard straight(m.notice) == wrong, m.ended, !m.connected, m.pairCode == nil, !m.showsPairCode
      else { return bad("wrong code: notice \(m.notice)") }
      // The exit can be handled before the reason line is read.
      let (late, _, _) = followupHarness()
      late.popoverOpen = true
      late.startPocket()
      guard let q = late.child else { return bad("wrong code late: start") }
      late.event("code 730915")
      late.event("pocket " + link)
      late.event("verify entry")
      late.helperExited(q)
      _ = late.take("verify failed wrong", from: q)
      guard straight(late.notice) == wrong else { return bad("wrong code late: \(late.notice)") }
      return true
    }

    // The screens still fit the menu with the large code and with the legacy field.
    run {
      let (m, _, _) = followupHarness()
      m.popoverOpen = true
      m.startPocket()
      m.event("code 730915")
      m.event("pocket " + link)
      let host = NSHostingController(rootView: Panel(m: m))
      let withCode = host.sizeThatFits(in: CGSize(width: 358, height: m.menuHeight))
      guard withCode.height > 0, withCode.height <= 650 else { return bad("panel: pairing with the code is \(withCode.height) high") }
      m.event("verify phone")
      let hostField = NSHostingController(rootView: Panel(m: m))
      let withField = hostField.sizeThatFits(in: CGSize(width: 358, height: m.menuHeight))
      guard withField.height > 0, withField.height <= 650 else { return bad("panel: legacy field is \(withField.height) high") }
      m.stop()
      return true
    }
    return passed
  }

  /// Remote pairing with an entry phone: the code goes to a 0600 file next to the link, only in remote mode,
  /// and is removed when the session starts, on stop, on a new QR, and when the phone is an old one.
  fileprivate func testRemoteCode() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL remote code: " + label); return false }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pairhop-remote-" + UUID().uuidString)
    RemotePair.directoryOverride = dir
    defer { RemotePair.directoryOverride = nil; try? FileManager.default.removeItem(at: dir) }
    func mode(_ url: URL) -> Int? {
      (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func contents(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    let link = pairhopSite.absoluteString + "/#pocket=" + String(repeating: "E", count: 43)
    var lines: [String] = []
    func fresh(remote: Bool) -> (Model, Process)? {
      let (m, _, _) = followupHarness()
      m.traceSink = { lines.append($0) }
      m.popoverOpen = !remote
      m.remote = remote
      m.startPocket()
      guard m.pocket, let child = m.child else { return nil }
      return (m, child)
    }

    // An entry phone, remote: the file is there before the link, 0600, and goes after the session starts.
    guard let (m, child) = fresh(remote: true) else { return bad("start") }
    m.event("code 730915")
    guard contents(RemotePair.codeFile) == "730915\n", mode(RemotePair.codeFile) == 0o600, !exists(RemotePair.file)
    else { return bad("code file before the link") }
    m.event("pocket " + link)
    guard exists(RemotePair.file), exists(RemotePair.codeFile) else { return bad("link and code together") }
    m.event("pairing 1")
    m.event("verify entry")
    guard m.child === child, contents(RemotePair.codeFile) == "730915\n", !exists(RemotePair.file)
    else { return bad("the code stays while the phone enters it, the link goes") }
    m.event("session pocket")
    guard m.connected, !exists(RemotePair.codeFile) else { return bad("session pocket must remove the code file") }
    m.stop()

    // A new QR replaces the code file; stop removes it.
    guard let (n, _) = fresh(remote: true) else { return bad("start 2") }
    n.event("code 111222")
    n.event("pocket " + link)
    n.event("code 333444")
    guard contents(RemotePair.codeFile) == "333444\n", mode(RemotePair.codeFile) == 0o600 else { return bad("new code replaces the old") }
    n.stop()
    guard !exists(RemotePair.codeFile), !exists(RemotePair.file) else { return bad("stop must remove both files") }

    // The helper exits mid pairing: the file goes with it.
    guard let (e, p) = fresh(remote: true) else { return bad("start 3") }
    e.event("code 555666")
    e.event("pocket " + link)
    e.event("verify entry")
    e.helperExited(p)
    guard !exists(RemotePair.codeFile) else { return bad("helper exit must remove the code file") }

    // An old phone: the field replaces the code, so the file goes too.
    guard let (o, _) = fresh(remote: true) else { return bad("start 4") }
    o.event("code 777888")
    o.event("pocket " + link)
    o.event("verify phone")
    guard !exists(RemotePair.codeFile) else { return bad("verify phone must remove the code file") }
    o.stop()

    // Not remote: no file is ever written.
    guard let (l, _) = fresh(remote: false) else { return bad("start 5") }
    l.event("code 222333")
    l.event("pocket " + link)
    guard !exists(RemotePair.codeFile), !exists(RemotePair.file) else { return bad("local pairing must not write remote files") }
    // The person already read the code with the QR: `verify entry` never pops the menu open.
    var popped = false
    l.openPopover = { popped = true }
    l.popoverOpen = false
    l.event("verify entry")
    guard !popped, l.codeEntry else { return bad("verify entry must not open the menu") }
    guard PairCode.label(entry: false) == "Your iPhone will ask for this code.",
      PairCode.label(entry: true) == "Enter this on your iPhone",
      PairCode.legacyWarning == "Only type a code your own iPhone is showing."
    else { return bad("copy") }
    l.stop()

    // Writing the code to the file never puts it in the trace.
    for line in lines where line.contains("730915") || line.contains("333444") || line.contains("555666") {
      return bad("the trace carries the code: \(line)")
    }
    return true
  }
}

// MARK: Paired card (spec-paired-card, Mac half)
//
// "Paired" means a trusted iPhone is stored and no Forget is waiting on a failed delete. Paired and idle, the
// menu shows the paired card and the idle trusted listener keeps running: opening the menu never stops it and
// never makes a code. Names are display text only. All state is in memory: a MemoryTrustStore, a throwaway
// defaults suite, and a fake launcher. Set POCKETDIVE_RENDER_DIR to also write the panel states as PNG files.

private func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

/// Renders a panel the way SwiftUI would draw it, into `name` inside POCKETDIVE_RENDER_DIR (when set).
@MainActor private func renderPanel(_ model: Model, name: String, confirmingForget: Bool = false) -> Bool {
  // Always renders (a blank or failed render fails the test); the files are written only when a directory is set.
  let dir = ProcessInfo.processInfo.environment["POCKETDIVE_RENDER_DIR"]
  for scheme in [ColorScheme.light, .dark] {
    let renderer = ImageRenderer(content: Panel(m: model, confirmingForget: confirmingForget).environment(\.colorScheme, scheme))
    renderer.scale = 2
    guard let image = renderer.nsImage, image.size.width == 358, image.size.height > 150,
      let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:])
    else { return false }
    guard let dir else { continue }
    let file = URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png")
    do { try png.write(to: file) } catch { return false }
  }
  return true
}

@MainActor extension Model {
  private func testMainMenuXR() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL main menu XR: " + label); return false }
    let (m, store, log) = followupHarness(stored: nil)
    defer { m.stop() }

    m.popoverOpen = true
    guard m.mainScreen == .setup, m.showsPairXRShortcut, m.canPairXR, renderPanel(m, name: "xr-home-setup")
    else { return bad("XR shortcut on unpaired setup") }
    m.screenLocked = true
    m.pairXR()
    guard !m.canPairXR, !m.privateMode, log.args.isEmpty else { return bad("locked Mac enters XR") }
    m.screenLocked = false
    m.installingMic = true
    m.pairXR()
    guard !m.canPairXR, !m.privateMode, log.args.isEmpty else { return bad("XR interrupts microphone setup") }
    m.installingMic = false

    m.pairXR()
    guard m.mainScreen == .privateViewer, !m.running, !m.shareSecondDisplay, log.args.isEmpty
    else { return bad("setup shortcut starts sharing without consent") }
    m.privateSharing(false)
    guard m.mainScreen == .pairing, let pairingHelper = m.child, log.args.count == 1, m.canPairXR
    else { return bad("back resumes unpaired iPhone pairing") }
    m.event("pocket " + pairhopSite.absoluteString + "/#pocket=" + String(repeating: "A", count: 43))
    guard m.qr != nil, m.showsPairXRShortcut, renderPanel(m, name: "xr-home-pairing")
    else { return bad("pairing menu layout with a QR") }

    m.poppedOut = true
    m.pairXR()
    guard !m.showsPairXRShortcut, !m.canPairXR, !m.privateMode, m.child === pairingHelper
    else { return bad("floating iPhone pairing window can open private sharing") }
    m.poppedOut = false
    m.pairXR()
    guard m.mainScreen == .privateViewer, m.child == nil, !m.running, !m.shareSecondDisplay, log.args.count == 1,
          isClosed(log.pipes[0]), store.value == nil else { return bad("idle pairing switches without sharing or setting trust") }
    m.privateSharing(false)
    guard m.mainScreen == .pairing, let nextHelper = m.child, nextHelper !== pairingHelper, log.args.count == 2
    else { return bad("back creates a fresh pairing") }

    m.event("pairing 1")
    m.pairXR()
    guard !m.showsPairXRShortcut, !m.canPairXR, !m.privateMode, m.child === nextHelper, log.args.count == 2
    else { return bad("XR interrupts a phone joining") }
    m.event("verify entry")
    m.pairXR()
    guard !m.showsPairXRShortcut, !m.canPairXR, !m.privateMode, m.child === nextHelper, m.codeEntry
    else { return bad("XR interrupts verification") }
    m.event("session pocket")
    m.pairXR()
    guard !m.showsPairXRShortcut, !m.canPairXR, !m.privateMode, m.child === nextHelper, m.connected
    else { return bad("XR interrupts a live iPhone") }
    m.endSession()
    guard m.mainScreen == .sessionClosed, m.showsPairXRShortcut, m.canPairXR
    else { return bad("XR shortcut missing after an iPhone session ends") }
    m.pairXR()
    m.dismissed()
    guard !m.privateMode, m.child == nil, !m.running
    else { return bad("dismissing unused XR blocks the next pairing") }
    m.opened()
    guard m.mainScreen == .pairing else { return bad("opening after dismissing XR does not resume pairing") }
    return true
  }

  private func testPairhopConsent() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL Pairhop consent: " + label); return false }
    let (m, _, log) = followupHarness(stored: nil)
    defer { m.stop() }
    m.displayProvider = { [701, 805, 906] }
    var dispatched: [PairhopPointer] = []
    m.testPairhopPointer = { dispatched.append($0) }
    m.popoverOpen = true
    m.pairXR()
    m.share(true)
    guard let helper = m.child, let pipe = log.pipes.last else { return bad("synthetic helper did not start") }
    func take(_ line: String) { _ = m.take(line, from: helper) }
    func drain() -> String { drained(pipe) }
    take("ready R1:synthetic-self-test")
    take("session 127.0.0.1")
    take("ph-start 8")
    take("ph-request 7 control")
    take("ph-pointer 8 tap 701 1 2")
    guard m.pairhopConsent == nil, dispatched.isEmpty else { return bad("stale or unapproved pointer") }
    take("ph-request 8 control")
    guard m.pairhopConsent == .control, !m.pairhopControlActive else { return bad("request skips local approval") }
    m.decidePairhop(true)
    guard m.pairhopControlActive, drain() == "ph-decision 8 control 1\n"
    else { return bad("control was not approved via helper pipe") }
    take("ph-pointer 8 tap 701 5 6")
    take("ph-pointer 8 tap 805 5 6")
    take("ph-pointer 8 tap 701 10001 6")
    take("ph-pointer 7 tap 701 5 6")
    guard dispatched == [.init(display: 701, action: .tap(5, 6))]
    else { return bad("pointer allowed outside current shared display or session") }
    take("ph-request 8 second")
    take("ph-pointer 8 tap 701 5 6")
    guard !m.pairhopControlActive, m.pairhopConsent == .second, dispatched.count == 1,
      drain() == "ph-decision 8 control 0\n" else { return bad("control survives a new approval prompt") }
    m.decidePairhop(true)
    guard drain() == "ph-decision 8 second 1 805\n" else { return bad("incorrect extended display") }
    take("ph-request 8 control")
    m.decidePairhop(true)
    _ = drain()
    take("ph-pointer 8 drag 805 0 0 10000 10000")
    take("ph-pointer 8 scroll 906 50 50 1")
    guard dispatched.count == 2, dispatched.last == .init(display: 805, action: .drag(0, 0, 10_000, 10_000))
    else { return bad("display grant leaked past exact selection") }
    take("ph-pointer 8 move 906 5 6")
    take("ph-pointer 8 move 805 10001 6")
    take("ph-pointer 7 move 805 5 6")
    take("ph-pointer 8 move 805 5")
    take("ph-pointer 8 move 805 5 6")
    guard dispatched.count == 2 else { return bad("private viewer moved the cursor") }
    take("ph-release 8 control")
    take("ph-pointer 8 move 805 5 6")
    take("ph-pointer 8 tap 701 5 6")
    take("ph-end 8")
    take("ph-start 8")
    take("ph-request 8 control")
    guard !m.pairhopControlActive, m.pairhopConsent == nil, dispatched.count == 2
    else { return bad("release or session end left control active") }
    take("ph-start 9")
    take("ph-request 9 control")
    m.decidePairhop(true)
    guard m.pairhopControlActive, drain() == "ph-decision 9 control 1\n"
    else { return bad("lock fixture did not have an active control grant") }
    m.screenDidLock()
    guard m.screenLocked, !m.pairhopControlActive, m.child == nil, !m.connected
    else { return bad("screen lock did not clear the live grant and session") }
    m.screenDidUnlock()
    guard !m.pairhopControlActive, !m.take("ph-pointer 9 tap 701 5 6", from: helper), dispatched.count == 2
    else { return bad("the previous helper regained control after unlock") }
    let onlyVirtual = Model.firstExtendedDisplay(in: [701, 805], main: 701, excluding: 805) { _ in false }
    let withPhysical = Model.firstExtendedDisplay(in: [701, 805, 906, 907], main: 701, excluding: 805) { $0 == 906 }
    guard onlyVirtual == nil, withPhysical == 907
    else { return bad("second display selection must exclude the Pairhop virtual display and mirrors") }
    let bounds = CGRect(x: -500, y: 10, width: 100, height: 200)
    guard PairhopPointer.point(10_000, 10_000, in: bounds) == CGPoint(x: -401, y: 209)
    else { return bad("pointer transform leaves the display") }
    return true
  }

  private func testRememberedPointer() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL remembered pointer: " + label); return false }
    let old = followupOld
    let other = String(repeating: "D", count: 43)
    let yes = "ph-decision 1 control 1\n"
    let suite = testDefaults()
    let (m, store, log) = followupHarness(defaults: suite)
    defer { m.stop() }
    m.displayProvider = { [701, 805] }
    m.testPairhopPointer = { _ in }

    func take(_ model: Model, _ line: String) {
      guard let child = model.child else { return }
      _ = model.take(line, from: child)
    }
    // A fresh trusted session with one pointer request. Returns what the request sent.
    func request(_ model: Model, _ log: LaunchLog) -> String {
      model.stop()
      model.startTrustedListener()
      take(model, "session trusted")
      take(model, "ph-start 1")
      guard !model.pairhopControlActive, let pipe = log.pipes.last else { return "not view only" }
      _ = drained(pipe)
      take(model, "ph-request 1 control")
      return drained(pipe)
    }
    func remember() -> Bool {
      _ = request(m, log)
      guard m.canRememberPointer else { return false }
      m.decidePairhop(true, remember: true)
      return m.pairhopControlActive && m.rememberedPointer != nil
    }

    guard request(m, log) == "", m.rememberedPointer == nil, m.pairhopConsent == .control, m.canRememberPointer
    else { return bad("an upgrade must still prompt") }
    m.decidePairhop(true)
    guard m.pairhopControlActive, m.rememberedPointer == nil, request(m, log) == "", m.pairhopConsent == .control
    else { return bad("allow once persisted") }

    guard remember(), let digest = m.rememberedPointer, digest != old, Model.validDigest(digest),
      suite.string(forKey: Model.rememberedPointerKey) == digest
    else { return bad("remember stores only a digest") }
    guard request(m, log) == yes, m.pairhopControlActive, m.pairhopConsent == nil
    else { return bad("remembered iPhone was not granted") }
    var moved: [PairhopPointer] = []
    m.testPairhopPointer = { moved.append($0) }
    take(m, "ph-pointer 1 move 906 5 6")
    take(m, "ph-pointer 1 move 701 10001 6")
    take(m, "ph-pointer 2 move 701 5 6")
    take(m, "ph-pointer 1 move 701 5")
    take(m, "ph-pointer 1 move 701 5 6")
    guard moved == [.init(display: 701, action: .move(5, 6))] else { return bad("approved menu move") }
    m.testPairhopPointer = { _ in }

    let (again, _, againLog) = followupHarness(defaults: suite)
    defer { again.stop() }
    again.testPairhopPointer = { _ in }
    guard request(again, againLog) == yes else { return bad("approval lost on relaunch") }

    store.value = other
    guard request(m, log) == "", m.pairhopConsent == .control else { return bad("another key was granted") }
    store.value = old
    _ = request(m, log)
    take(m, "ph-release 1 control")
    store.value = other
    take(m, "ph-request 1 control")
    guard !m.pairhopControlActive, m.pairhopConsent == .control, !m.canRememberPointer
    else { return bad("vault changed under a running helper") }
    store.value = old

    m.testPairhopPointer = nil
    guard request(m, log) == "", !m.pairhopControlActive else { return bad("granted without permission") }
    m.testPairhopPointer = { _ in }
    _ = request(m, log)
    take(m, "ph-release 1 control")
    m.lockProbe = { true }
    take(m, "ph-request 1 control")
    guard !m.pairhopControlActive else { return bad("granted while locked") }
    m.lockProbe = nil

    _ = request(m, log)
    m.forgetRememberedPointer()
    guard !m.pairhopControlActive, m.rememberedPointer == nil,
      suite.object(forKey: Model.rememberedPointerKey) == nil, request(m, log) == ""
    else { return bad("revoke of active control") }
    guard remember() else { return bad("remember again") }
    m.stop()
    m.forgetRememberedPointer()
    guard m.rememberedPointer == nil else { return bad("revoke while idle") }

    guard remember() else { return bad("remember before phone revoke") }
    take(m, "trust revoked")
    guard m.rememberedPointer == nil else { return bad("phone revoke kept approval") }
    store.value = old

    for fails in [false, true] {
      guard remember() else { return bad("remember before forget") }
      store.failDelete = fails
      m.forgetTrustedIPhone()
      guard m.rememberedPointer == nil else { return bad("forget kept approval") }
      store.failDelete = false
      m.resumePendingForget()
      store.value = old
    }

    // A code pairing is eligible only once the phone confirmed it stored the new key.
    guard remember() else { return bad("remember before replacement") }
    let stale = m.rememberedPointer
    m.stop()
    m.popoverOpen = true
    m.startPocket()
    guard m.pocket, let candidate = m.candidateTrust else { return bad("code pairing did not start") }
    take(m, "verify entry")
    take(m, "session pocket")
    take(m, "ph-start 1")
    take(m, "ph-request 1 control")
    guard m.pairhopConsent == .control, !m.canRememberPointer else { return bad("unconfirmed QR eligible") }
    m.decidePairhop(true, remember: true)
    guard m.rememberedPointer == stale else { return bad("unconfirmed QR changed the remembered approval") }
    take(m, "ph-release 1 control")
    take(m, "trust stored")
    guard m.rememberedPointer == nil else { return bad("replacement kept the old approval") }
    take(m, "ph-request 1 control")
    guard !m.pairhopControlActive, m.canRememberPointer else { return bad("confirmed pairing not eligible") }
    m.decidePairhop(true, remember: true)
    guard m.rememberedPointer == Model.pointerDigest(candidate), m.rememberedPointer != stale
    else { return bad("new pairing not bound to its own key") }

    // A private viewer never uses or saves it.
    m.stop()
    m.pairXR()
    m.share(true)
    take(m, "ready R1:synthetic-self-test")
    take(m, "session 127.0.0.1")
    take(m, "ph-start 1")
    take(m, "ph-request 1 control")
    let saved = m.rememberedPointer
    guard m.pairhopConsent == .control, !m.pairhopControlActive, !m.canRememberPointer
    else { return bad("private viewer auto granted") }
    m.decidePairhop(true, remember: true)
    guard m.rememberedPointer == saved else { return bad("private viewer saved approval") }
    guard saved != nil, m.pairhopControlActive else { return bad("private grant fixture") }
    m.forgetRememberedPointer()
    guard m.rememberedPointer == nil, m.pairhopControlActive else { return bad("revoke ended private control") }
    return true
  }

  private func testPairedXR() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL paired XR: " + label); return false }
    let (m, store, log) = followupHarness()
    let board = NSPasteboard.withUniqueName()
    defer { m.stop(); board.releaseGlobally() }

    m.opened()
    guard let listener = m.child, m.showsPairXRShortcut, m.canPairXR else { return bad("XR action unavailable above paired card") }
    m.event("trust seen " + String(repeating: "ab", count: 32))
    m.pairXR()
    guard !m.canEnterPrivateSharing, !m.privateMode, m.child === listener else { return bad("XR interrupted a phone handshake") }
    m.stop()
    m.startTrustedListener()
    m.event("session trusted")
    m.event("xr-client aura")
    m.pairXR()
    guard m.connected, !m.privateMode, !m.auraActive, m.microphoneStatusLabel == "iPhone mic off"
    else { return bad("trusted iPhone session or microphone label") }
    m.endSession()

    m.pairXR()
    guard m.mainScreen == .privateViewer, m.child == nil, !m.shareSecondDisplay, store.value == followupOld,
          let pipe = log.pipes.last, isClosed(pipe) else { return bad("enter XR without changing trust") }
    m.notice = "Simulated private network failure"
    m.dismissed()
    m.opened()
    guard m.mainScreen == .pairedCard, m.listenerReady, store.value == followupOld, m.pairedNotice.isEmpty
    else { return bad("return to the paired card without a stale private network error") }

    m.pairXR()
    m.shareSecondDisplay = true
    m.share(true)
    guard let helper = m.child, log.args.last?.contains("-second-display") == true else { return bad("XR host missing display consent") }
    let invitation = "R1:synthetic-self-test"
    guard m.take("ready " + invitation, from: helper), m.running, m.showsPrivateQR
    else { return bad("private host opens the QR automatically") }
    let layout = NSHostingController(rootView: Panel(m: m))
    let size = layout.sizeThatFits(in: CGSize(width: 358, height: m.menuHeight))
    guard size.width == 358, size.height > 360, size.height <= m.menuHeight else { return bad("XR pairing menu fits") }

    m.copyPrivateInvitation(to: board, expiresAfter: .milliseconds(10))
    guard board.string(forType: .string) == invitation, m.privateInvitationCopied,
          board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true,
          board.types?.contains(.init("org.nspasteboard.TransientType")) == true else { return bad("concealed invitation copy") }
    pump(0.15)
    guard board.string(forType: .string) == nil, !m.privateInvitationCopied else { return bad("invitation expiry") }

    m.copyPrivateInvitation(to: board)
    m.dismissed()
    guard m.privateInvitationCopied, board.string(forType: .string) == invitation
    else { return bad("copy survives closing the menu for local paste") }
    m.opened()
    guard m.mainScreen == .privateViewer, m.child === helper, m.running, !m.showsPrivateQR, m.qr != nil,
          board.string(forType: .string) == invitation else { return bad("reopen in private sharing") }
    m.setPrivateQRVisible(true)
    guard m.showsPrivateQR else { return bad("reveal the current QR again") }

    m.clearCopiedPrivateInvitation()
    guard board.string(forType: .string) == nil, !m.privateInvitationCopied else { return bad("explicit clipboard cancellation") }

    m.copyPrivateInvitation(to: board, expiresAfter: .milliseconds(10))
    board.clearContents()
    board.setString("later clipboard contents", forType: .string)
    pump(0.15)
    guard !m.privateInvitationCopied, board.string(forType: .string) == "later clipboard contents"
    else { return bad("expiry preserves newer clipboard contents") }
    m.share(false)
    guard board.string(forType: .string) == "later clipboard contents" else { return bad("stopping sharing preserves newer clipboard contents") }

    m.pairXR()
    m.shareSecondDisplay = true
    m.share(true)
    guard let nextHelper = m.child, nextHelper !== helper, m.take("ready " + invitation, from: nextHelper), m.running
    else { return bad("start private sharing again") }
    m.copyPrivateInvitation(to: board)
    m.event("xr-client aura")
    guard !m.auraActive else { return bad("Aura metadata before a live session") }
    m.event("xr-client meta")
    guard m.glassesMode == nil else { return bad("Meta metadata before a live session") }
    m.event("session 127.0.0.1")
    guard !m.auraActive, m.microphoneStatusLabel == "Device mic off"
    else { return bad("unidentified private viewer microphone label") }
    guard !m.take("xr-client aura", from: helper), !m.auraActive else { return bad("stale helper activates Aura") }
    var badgeUpdates: [Bool] = []
    m.updateIcon = { [weak m] in
      if let m { badgeUpdates.append(m.auraActive) }
    }
    defer { m.updateIcon = nil }
    m.event("xr-client aura")
    guard m.auraActive, m.peer == "Pairhop XR · XREAL Aura · 127.0.0.1" else { return bad("Aura session and peer label") }
    guard badgeUpdates.last == true, m.microphoneStatusLabel == "XR mic off"
    else { return bad("Aura badge or muted microphone label") }
    m.event("voice 1")
    guard m.microphoneStatusLabel == "XR mic live" else { return bad("Aura live microphone label") }
    m.event("voice 0")
    badgeUpdates.removeAll()
    m.event("xr-client android")
    guard badgeUpdates.last == false, m.microphoneStatusLabel == "Device mic off"
    else { return bad("Android viewer badge or microphone label") }
    m.event("xr-client unknown")
    guard !m.auraActive, m.peer == "Pairhop XR · Android · 127.0.0.1" else { return bad("Android session and peer label") }
    m.event("xr-client aura")
    guard m.auraActive else { return bad("Aura session does not reactivate") }
    badgeUpdates.removeAll()
    m.event("session -")
    guard !m.auraActive, !m.connected, m.running else { return bad("Aura status persists after disconnect") }
    guard badgeUpdates.last == false else { return bad("Aura disconnect does not clear the badge") }
    m.event("session 127.0.0.1")
    guard !m.auraActive else { return bad("stale Aura status on the next private session") }
    guard !m.take("xr-client meta", from: helper), m.glassesMode == nil
    else { return bad("stale helper activates Meta") }
    var glassesUpdates: [GlassesStatus.Mode?] = []
    m.updateIcon = { [weak m] in glassesUpdates.append(m?.glassesMode) }
    m.event("xr-client meta")
    guard m.glassesMode == .meta, glassesUpdates == [.meta],
          m.status == "Meta glasses mode active", m.peer == "iPhone · Meta glasses · 127.0.0.1",
          m.microphoneStatusLabel == "Device mic off"
    else { return bad("Meta glasses mode, menu status or microphone label") }
    m.event("xr-client ios")
    guard m.connected, m.glassesMode == nil, glassesUpdates == [.meta, nil],
          m.status == "Connected", m.peer == "iPhone · 127.0.0.1"
    else { return bad("leaving Meta glasses mode keeps the iPhone session") }
    m.event("xr-client meta")
    m.event("session -")
    guard !m.connected, m.glassesMode == nil, glassesUpdates == [.meta, nil, .meta, nil]
    else { return bad("Meta mode persists after disconnect") }
    m.event("session 127.0.0.1")
    guard m.glassesMode == nil else { return bad("stale Meta status on the next private session") }
    m.event("xr-client aura")
    guard m.auraActive else { return bad("Aura reconnect must reactivate status") }
    m.share(false)
    guard board.string(forType: .string) == nil, !m.running, !m.privateMode, !m.shareSecondDisplay, !m.auraActive,
          m.mainScreen == .pairedCard, m.listenerReady, store.value == followupOld else { return bad("return to paired iPhone when sharing stops") }
    guard !m.take("ready " + invitation, from: helper) else { return bad("stale private host event accepted") }
    m.copyPrivateInvitation(to: board)
    guard board.string(forType: .string) == nil else { return bad("copy enabled after the private host stopped") }

    m.pairXR()
    m.share(true)
    guard let brokenHelper = m.child, m.take("ready invalid", from: brokenHelper),
          m.child == nil, !m.running, !m.showsPrivateQR, !m.notice.isEmpty
    else { return bad("malformed private ready line leaves host stuck") }
    m.share(true)
    guard let backgroundHelper = m.child, m.take("ready " + invitation, from: backgroundHelper), m.running
    else { return bad("retry after malformed ready line") }
    m.event("session 127.0.0.1")
    m.event("xr-client aura")
    guard m.auraActive else { return bad("missing Aura status before helper exit") }
    m.dismissed()
    m.helperExited(backgroundHelper)
    guard !m.auraActive else { return bad("Aura status persists after helper exit") }
    m.opened()
    guard m.mainScreen == .pairedCard, m.listenerReady, m.pairedNotice == Model.privateSharingStoppedNotice,
          store.value == followupOld else { return bad("private host failure preserves trust and explains the stop") }
    m.screenOK = false
    guard m.mainScreen == .pairedNeedsScreen, m.showsPairXRShortcut, m.canPairXR
    else { return bad("XR shortcut missing when a paired Mac needs screen permission") }
    m.screenOK = true
    m.beginVoiceSetup()
    guard m.voiceSetup, !m.showsPairXRShortcut, m.canPairXR
    else { return bad("Advanced XR entry unavailable during paired voice setup") }
    m.pairXR()
    guard m.privateMode, !m.voiceSetup, !m.running else { return bad("Advanced XR entry interrupts setup incorrectly") }
    m.privateSharing(false)
    store.failDelete = true
    m.forgetTrustedIPhone()
    m.pairXR()
    guard m.privateMode, m.notice == forgetFailedNotice
    else { return bad("XR entry clears the failed iPhone removal notice") }
    return true
  }

  fileprivate func testPairedCard() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL paired card: " + label); return false }
    var passed = true
    func run(_ block: @MainActor () -> Bool) { if !block() { passed = false } }
    let site = pairhopSite.absoluteString
    let old = followupOld
    let key = String(repeating: "B", count: 43)
    let forgetFailed = "Couldn't forget this iPhone. Try again."
    func onlyListeners(_ log: LaunchLog) -> Bool { log.args.allSatisfy { $0.contains("-trusted") } }

    // 1 and 2: opening the menu while paired leaves the idle listener alone, or starts one. Never a code.
    run {
      let (m, _, log) = followupHarness()
      guard !m.listenerReady else { return bad("ready before any listener") }
      m.opened()
      guard log.args.count == 1, onlyListeners(log), m.trustedListening, m.listenerReady, !m.pocket, m.qr == nil,
        m.showsPairedCard, m.paired
      else { return bad("open with no listener starts one, no code") }
      let first = m.child
      for _ in 0..<3 { m.opened() }
      guard log.args.count == 1, m.child === first, !isClosed(log.pipes[0]), m.listenerReady, !m.pocket
      else { return bad("open must not stop the idle listener or make a code") }
      m.dismissed()
      m.opened()
      guard log.args.count == 1, m.child === first, m.listenerReady else { return bad("close and open again") }
      m.stop()
      return true
    }
    // Not "Ready" until the listener is really up (a locked screen, no displays, a failed launch).
    run {
      let (m, _, log) = followupHarness()
      m.screenLocked = true
      m.opened()
      guard log.args.isEmpty, m.showsPairedCard, !m.listenerReady else { return bad("ready without a listener") }
      m.screenLocked = false
      m.startTrustedListener()
      guard m.listenerReady else { return bad("listener up") }
      m.event("session trusted")
      guard !m.listenerReady else { return bad("ready while connected") }
      m.stop()
      return true
    }
    // 3: not paired, the menu opens to a code, as before.
    run {
      let (m, _, log) = followupHarness(stored: nil)
      m.opened()
      guard !m.paired, log.args.count == 1, !onlyListeners(log), m.pocket, !m.showsPairedCard else { return bad("unpaired open") }
      m.stop()
      return true
    }
    // 1: after End, after the phone ends, after the helper exits: the paired card, never "Session closed".
    run {
      let (m, _, log) = followupHarness()
      m.popoverOpen = true
      m.startTrustedListener()
      m.event("session trusted")
      m.endSession()
      guard m.ended, m.showsPairedCard, log.args.count == 2, m.listenerReady, !m.pocket else { return bad("after End") }
      m.event("session trusted")
      m.event("session -")
      guard m.showsPairedCard, log.args.count == 3, m.listenerReady, !m.connected else { return bad("after the phone ends") }
      m.helperExited(m.child!)
      guard m.showsPairedCard, log.args.count == 4, m.listenerReady else { return bad("after helper exit") }
      m.opened()
      guard !m.ended, log.args.count == 4, onlyListeners(log) else { return bad("open after all that") }
      m.stop()
      return true
    }
    // End never unpairs.
    run {
      let (m, store, _) = followupHarness()
      m.startTrustedListener()
      m.event("session trusted")
      m.endSession()
      guard store.value == old, store.deletes == 0, m.paired else { return bad("End touched the trust key") }
      m.stop()
      return true
    }
    // 3: every local route to a code obeys the same rule while paired.
    run {
      let (m, _, log) = followupHarness()
      m.popoverOpen = true
      m.startTrustedListener()
      m.newCode()
      guard log.args.count == 1, !m.pocket, m.listenerReady else { return bad("New code while paired") }
      m.continueWithoutVoice()
      guard !m.pocket, onlyListeners(log), m.showsPairedCard else { return bad("continue without voice while paired") }
      m.privateSharing(true)
      guard !m.trustedListening, !m.pocket else { return bad("private on") }
      m.privateSharing(false)
      guard !m.pocket, m.trustedListening, onlyListeners(log), m.showsPairedCard else { return bad("private off while paired") }
      m.codeExpired()
      guard !m.pocket, m.trustedListening, onlyListeners(log), m.showsPairedCard else { return bad("code expired while paired") }
      m.stop()
      return true
    }
    // The same routes still make a code when nobody is paired.
    run {
      let (m, _, log) = followupHarness(stored: nil)
      m.popoverOpen = true
      m.newCode()
      guard m.pocket, log.args.count == 1 else { return bad("New code unpaired") }
      m.stop()
      m.privateSharing(true)
      m.privateSharing(false)
      guard m.pocket else { return bad("private off unpaired") }
      m.event("pocket " + site + "/#pocket=" + key)
      m.codeExpired()
      guard m.pocket, log.args.count == 3 else { return bad("code expired unpaired rotates") }
      m.stop()
      return true
    }
    // Remote pairing still works while paired, and its code can rotate.
    run {
      let (m, _, log) = followupHarness()
      m.startTrustedListener()
      RemotePair.handle("start", m)
      guard m.pocket, m.remote, log.args.count == 2, !log.args[1].contains("-trusted"), !m.showsPairedCard
      else { return bad("remote pairing while paired") }
      m.popoverOpen = true
      m.codeExpired()
      guard m.pocket, m.remote, log.args.count == 3 else { return bad("remote code rotates") }
      RemotePair.handle("stop", m)
      guard !m.pocket, !m.remote, m.trustedListening, m.showsPairedCard else { return bad("remote stop") }
      m.stop()
      return true
    }
    // 4: Forget with the menu open goes straight to a code. A failed delete keeps today's behavior.
    run {
      let (m, store, log) = followupHarness()
      m.popoverOpen = true
      m.startTrustedListener()
      m.forgetFromMenu()
      guard store.value == nil, !m.paired, m.pocket, log.args.count == 2, !log.args[1].contains("-trusted"), !m.showsPairedCard
      else { return bad("forget goes to pairing") }
      m.stop()
      let (n, nstore, nlog) = followupHarness()
      n.popoverOpen = true
      n.startTrustedListener()
      nstore.failDelete = true
      n.forgetFromMenu()
      guard nstore.value == old, n.forgetPending, !n.paired, straight(n.notice) == forgetFailed, !n.showsPairedCard,
        nlog.args.count == 2, !nlog.args[1].contains("-trusted")
      else { return bad("failed forget keeps the notice") }
      n.stop()
      return true
    }
    // 5: Screen Recording missing is never "Ready". Voice not set up keeps the paired card, with a way in.
    run {
      let (m, _, log) = followupHarness()
      m.screenOK = false
      m.opened()
      guard log.args.isEmpty, !m.showsPairedCard, m.pairedNeedsScreen, !m.listenerReady else { return bad("screen missing") }
      m.screenOK = true
      m.opened()
      guard log.args.count == 1, m.showsPairedCard, !m.pairedNeedsScreen, m.listenerReady else { return bad("screen allowed") }
      m.stop()
      return true
    }
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.opened()
      guard m.showsPairedCard, !m.voiceReady, log.args.count == 1, log.args[0].contains("-no-voice"), m.listenerReady
      else { return bad("voice missing keeps the paired card") }
      m.opened()
      guard log.args.count == 1, m.showsPairedCard else { return bad("voice missing: second open") }
      m.beginVoiceSetup()
      guard m.voiceSetup, !m.showsPairedCard, m.child == nil, !m.trustedListening, !m.viewOnly, isClosed(log.pipes[0]),
        m.paired, !m.pocket
      else { return bad("voice setup steps aside for the listener") }
      m.opened()  // still not ready: stays on the voice steps, no listener, no code
      guard m.voiceSetup, log.args.count == 1, !m.pocket else { return bad("open during voice setup") }
      // Back out without voice: paired card, listener running.
      m.continueWithoutVoice()
      guard !m.voiceSetup, m.showsPairedCard, log.args.count == 2, onlyListeners(log), m.listenerReady, !m.pocket
      else { return bad("continue without voice from voice setup") }
      m.stop()
      // Finish voice setup: the next check brings the paired card back with a listener in full mode.
      m.beginVoiceSetup()
      m.skydiveOK = true
      m.driver = true
      m.accessOK = true
      m.opened()
      guard !m.voiceSetup, m.showsPairedCard, m.listenerReady, log.args.count == 3, !log.args[2].contains("-no-voice"), !m.pocket
      else { return bad("voice setup done") }
      m.dismissed()
      guard !m.voiceSetup else { return bad("closing the menu leaves voice setup") }
      m.stop()
      return true
    }
    // The idle listener that fell back to view only goes back to full mode when the menu opens and voice is ready.
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.startTrustedListener()
      m.skydiveOK = true
      m.driver = true
      m.accessOK = true
      m.opened()
      guard log.args.count == 2, !log.args[1].contains("-no-voice"), m.listenerReady, !m.pocket else { return bad("recheck on open") }
      m.stop()
      return true
    }
    // Names. Display only: they come from `device <base64>` and are cleaned again here.
    run {
      let defaults = testDefaults()
      let (m, store, log) = followupHarness(defaults: defaults)
      var lines: [String] = []
      m.traceSink = { lines.append($0) }
      guard m.pairedName == "Your iPhone" else { return bad("name fallback") }
      m.startTrustedListener()
      // Before a session: held, not shown.
      m.event("device " + b64("Dana\u{2019}s iPhone"))
      guard m.pairedName == "Your iPhone" else { return bad("name shown before the session") }
      m.event("session trusted")
      guard m.pairedName == "Dana\u{2019}s iPhone", store.value == old else { return bad("trusted session saves the name") }
      // A resume reports it again, and a new name replaces it (same trusted phone).
      m.event("device " + b64("Dana Phone"))
      guard m.pairedName == "Dana Phone" else { return bad("resume renames") }
      // Junk never ends the session or changes anything.
      for junk in ["device", "device !!!", "device " + b64("\u{202E}\n"), "device " + b64("   "),
        "device " + String(repeating: "QUJD", count: 200)] {
        m.event(junk)
      }
      guard m.connected, m.pairedName == "Dana Phone", store.value == old else { return bad("junk name") }
      m.event("device " + b64("  Evil\u{202E}name\nline\u{0}  "))
      guard m.pairedName == "Evilnameline" else { return bad("name cleaned again") }
      m.event("device " + b64(String(repeating: "x", count: 200)))
      guard m.pairedName == String(repeating: "x", count: 64) else { return bad("name capped") }
      m.event("session -")
      guard m.pairedName == String(repeating: "x", count: 64), m.paired else { return bad("end keeps the name") }
      guard !lines.contains(where: { $0.contains("Dana") || $0.contains("xxxx") || $0.contains("Evil") || $0.contains("RGFu") }),
        lines.contains("line device")
      else { return bad("a name reached the trace") }
      // The name never decides trust: it neither pairs, replaces nor revokes anything.
      guard store.value == old, store.saves == 0, store.deletes == 0, log.args.allSatisfy({ $0.contains("-trusted") })
      else { return bad("a name changed trust") }
      // Forget clears it.
      m.forgetTrustedIPhone()
      guard m.pairedName == "Your iPhone", defaults.string(forKey: Model.phoneNameKey) == nil else { return bad("forget clears the name") }
      return true
    }
    run {
      // A name outside a session of the trusted phone is never kept.
      let defaults = testDefaults()
      let (m, _, _) = followupHarness(defaults: defaults)
      m.event("device " + b64("Stranger"))
      m.startTrustedListener()
      m.event("device " + b64("Stranger"))
      m.stop()
      m.event("session trusted")
      guard m.pairedName == "Your iPhone", defaults.string(forKey: Model.phoneNameKey) == nil else { return bad("stray name kept") }
      return true
    }
    run {
      // Code pairing: the name is kept only once this phone is the trusted one (trust stored).
      let defaults = testDefaults()
      defaults.set("Old Phone", forKey: Model.phoneNameKey)
      let (m, store, _) = followupHarness(defaults: defaults)
      @MainActor func pair(name: String?, stored: Bool) {
        m.stop()
        m.popoverOpen = true
        m.startPocket()
        m.event("pocket " + site + "/#pocket=" + key)
        m.event("code 123456")
        m.event("verify entry")
        if let name { m.event("device " + b64(name)) }
        m.event("session pocket")
        if stored { m.event("trust stored") }
      }
      pair(name: "New Phone", stored: false)
      guard m.connected, m.pairedName == "Old Phone", store.value == old else { return bad("a kept-current session renames the Mac's phone") }
      m.event("device " + b64("Still New"))
      guard m.pairedName == "Old Phone" else { return bad("resume of an unstored session renames") }
      pair(name: "New Phone", stored: true)
      guard m.pairedName == "New Phone", store.value != old else { return bad("trust stored saves the name") }
      m.event("device " + b64("New Phone 2"))
      guard m.pairedName == "New Phone 2" else { return bad("resume after trust stored") }
      // A new trusted phone that sent no name leaves no stale name.
      pair(name: nil, stored: true)
      guard m.pairedName == "Your iPhone", defaults.string(forKey: Model.phoneNameKey) == nil else { return bad("stale name after a new phone") }
      // Its revoke clears too.
      m.stop()
      m.startTrustedListener()
      m.event("device " + b64("Again"))
      m.event("session trusted")
      guard m.pairedName == "Again" else { return bad("name again") }
      m.event("trust revoked")
      guard m.pairedName == "Your iPhone", !m.hasTrustedIPhone else { return bad("revoke clears the name") }
      m.stop()
      return true
    }
    // Name cleaning matches the helper.
    run {
      let cases: [(String, String)] = [
        ("Dana\u{2019}s iPhone", "Dana\u{2019}s iPhone"), ("  a \n", "a"), ("line1\nline2", "line1line2"),
        ("abc\u{202E}def\u{202C}", "abcdef"), ("x\u{2066}y\u{2069}z\u{200E}w\u{200F}", "xyzw"),
        ("sep\u{2028}para\u{2029}end\u{85}", "sepparaend"), ("\u{202E}\u{202D}", ""), ("   \n\t ", ""),
        ("\u{1F468}\u{200D}\u{1F4BB}", "\u{1F468}\u{200D}\u{1F4BB}"),
      ]
      for (raw, want) in cases where DeviceName.clean(raw) != want { return bad("clean \(raw.debugDescription)") }
      guard DeviceName.clean(String(repeating: "\u{E9}", count: 200)).unicodeScalars.count == 64,
        DeviceName.clean(String(repeating: "a", count: 63) + " b") == String(repeating: "a", count: 63),
        DeviceName.shown(nil) == "Your iPhone", DeviceName.shown(" \n") == "Your iPhone", DeviceName.decode("%%%") == nil,
        DeviceName.decode(b64("Dana")) == "Dana", !DeviceName.thisMac().hasSuffix(".local"),
        !DeviceName.thisMac().contains("\n")
      else { return bad("clean limits") }
      return true
    }
    // The helper's `device` line is known to the trace, which keeps only the word.
    run {
      guard PairingTrace.lineKind("device " + b64("Dana")) == "device",
        PairingTrace.lineKind("device") == "device"
      else { return false }
      return true
    } 
    // Copy: no em or en dashes, the new words, and the old ones gone.
    run {
      let bundle = [VerifyFailure.generic, VerifyFailure.couldNotPair, forgetFailedNotice]
      guard bundle.allSatisfy({ !$0.contains("\u{2014}") && !$0.contains("\u{2013}") }) else { return bad("dash in copy") }
      return true
    }

    // The panel, rendered in every paired state. With POCKETDIVE_RENDER_DIR set the images are written there.
    run {
      let dir = ProcessInfo.processInfo.environment["POCKETDIVE_RENDER_DIR"]
      if let dir { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
      let defaults = testDefaults()
      defaults.set("Dana\u{2019}s iPhone", forKey: Model.phoneNameKey)
      let (ready, _, _) = followupHarness(defaults: defaults)
      ready.menuHeight = 650
      ready.opened()
      guard ready.listenerReady, renderPanel(ready, name: "paired-ready") else { return bad("render ready") }
      let host = NSHostingController(rootView: Panel(m: ready))
      let size = host.sizeThatFits(in: CGSize(width: 358, height: ready.menuHeight))
      guard size.height > 250, size.height < 520 else { return bad("paired card height \(size.height)") }
      ready.stop()
      let (starting, _, _) = followupHarness(defaults: defaults)
      guard starting.showsPairedCard, !starting.listenerReady, renderPanel(starting, name: "paired-starting") else { return bad("render starting") }
      guard renderPanel(starting, name: "paired-forget", confirmingForget: true) else { return bad("render forget") }
      let (long, _, _) = followupHarness(defaults: testDefaults())
      long.defaults.set(String(repeating: "Wide name ", count: 12), forKey: Model.phoneNameKey)
      long.opened()
      guard renderPanel(long, name: "paired-longname") else { return bad("render long name") }
      long.stop()
      let (voice, _, _) = followupHarness(defaults: defaults)
      voice.viewOnly = false
      voice.skydiveOK = false
      voice.driver = false
      voice.opened()
      guard voice.showsPairedCard, !voice.voiceReady, renderPanel(voice, name: "paired-no-voice") else { return bad("render no voice") }
      voice.beginVoiceSetup()
      guard renderPanel(voice, name: "paired-voice-setup") else { return bad("render voice setup") }
      voice.stop()
      let (screen, _, _) = followupHarness(defaults: defaults)
      screen.screenOK = false
      screen.opened()
      guard screen.pairedNeedsScreen, renderPanel(screen, name: "paired-no-screen") else { return bad("render no screen") }
      let (fresh, _, _) = followupHarness(stored: nil, defaults: testDefaults())
      guard renderPanel(fresh, name: "unpaired-setup") else { return bad("render unpaired") }
      return true
    }
    return passed
  }
}

// MARK: Mic release (mac-mic track). Simulated readers only: no real device, no real Skydive.
@MainActor extension Model {
  private func testMicRelease() -> Bool {
    func bad(_ why: String) -> Bool { print("FAIL: mic release \(why)"); return false }
    func proc(_ b: String?, _ input: Bool?, pid: Int32 = 10) -> AudioProcess { AudioProcess(bundle: b, pid: pid, input: input) }
    let sky = "com.openai.sky.dive"
    // Reading CoreAudio: only known idle counts as idle.
    guard MicCapture.classify(nil, ownPID: 1) == .unknown else { return bad("api missing is unknown") }
    guard MicCapture.classify([], ownPID: 1) == .idle else { return bad("no processes") }
    guard MicCapture.classify([proc(sky, true)], ownPID: 1) == .capturing else { return bad("sky capturing") }
    guard MicCapture.classify([proc(sky, false), proc("com.electron.wispr-flow.helper", true)], ownPID: 1) == .idle else { return bad("other app capturing") }
    guard MicCapture.classify([proc("com.openai.codex.helper", true)], ownPID: 1) == .capturing else { return bad("any com.openai") }
    guard MicCapture.classify([proc(sky, nil)], ownPID: 1) == .unknown else { return bad("read error") }
    guard MicCapture.classify([proc(nil, false)], ownPID: 1) == .idle else { return bad("unreadable identity with confirmed idle input") }
    guard MicCapture.classify([proc(nil, nil)], ownPID: 1) == .unknown else { return bad("unreadable process input") }
    guard MicCapture.classify([proc("", true)], ownPID: 1) == .unknown else { return bad("unnamed capturing process") }
    guard MicCapture.classify([proc("", true, pid: 1)], ownPID: 1) == .idle else { return bad("own process") }
    guard MicCapture.classify([proc(sky, true), proc("", nil)], ownPID: 1) == .capturing else { return bad("capturing beats unknown") }
    // The evidence case: Skydive open, launcher shows no mic button, CoreAudio says idle.
    // Each sample is 0.125 s after the last, like finish()'s loop.
    var clock = 0.0
    func sample(_ capture: Capture, button: Listening.Action? = nil, running: Bool = true, expand: Bool = false) -> MicRelease.Sample {
      clock += 0.125
      return .init(running: running, button: button, capture: capture, canExpand: expand, now: clock)
    }
    // CoreAudio idle must hold for at least 2 s (17 samples, 2.0 s apart first to last) before it confirms.
    var evidence = MicRelease(starting: false)
    for i in 1..<17 { guard evidence.check(sample(.idle)) == .wait else { return bad("evidence confirmed early at sample \(i)") } }
    guard evidence.check(sample(.idle)) == .confirmed else { return bad("evidence confirms after 2 s") }
    // The same idle, sampled slowly (the watch, once a second), also needs the 2 s, not a sample count.
    var slow = MicRelease(starting: false)
    var slowClock = 0.0
    for i in 1...3 { slowClock += 0.5; guard slow.check(.init(running: true, button: nil, capture: .idle, canExpand: false, now: slowClock)) == .wait else { return bad("slow idle early \(i)") } }
    slowClock += 1
    guard slow.check(.init(running: true, button: nil, capture: .idle, canExpand: false, now: slowClock)) == .confirmed else { return bad("slow idle confirms after 2 s") }
    // Skydive not running counts as stopped.
    var closed = MicRelease(starting: false)
    guard closed.check(sample(.unknown, running: false)) == .confirmed else { return bad("not running") }
    // Unknown is never stopped, however long it lasts, and nothing is pressed.
    var unknown = MicRelease(starting: false)
    for _ in 0..<60 { guard unknown.check(sample(.unknown, expand: true)) == .wait else { return bad("unknown waits") } }
    // One capturing sample in the middle restarts the count.
    var flicker = MicRelease(starting: false)
    for _ in 0..<12 { _ = flicker.check(sample(.idle)) }
    guard flicker.check(sample(.capturing)) == .wait else { return bad("flicker") }
    for _ in 0..<16 { guard flicker.check(sample(.idle)) == .wait else { return bad("flicker count restarts") } }
    guard flicker.check(sample(.idle)) == .confirmed else { return bad("flicker then idle") }
    // A starting connection waits at least as long.
    var starting = MicRelease(starting: true)
    for i in 1..<17 { guard starting.check(sample(.idle)) == .wait else { return bad("starting early \(i)") } }
    guard starting.check(sample(.idle)) == .confirmed else { return bad("starting confirms") }
    // Visible Mute or pending beats an idle CoreAudio reading: press it first, never confirm on CoreAudio.
    var live = MicRelease(starting: false)
    guard live.check(sample(.idle, button: .stop)) == .press else { return bad("mute pressed first") }
    live.pressed(.stop)
    for _ in 0..<20 { guard live.check(sample(.idle, button: .stop)) == .wait else { return bad("mute beats coreaudio") } }
    for _ in 0..<3 { guard live.check(sample(.capturing, button: .start)) == .wait else { return bad("idle label count") } }
    guard live.check(sample(.capturing, button: .start)) == .confirmed else { return bad("stable idle label confirms") }
    var pending = MicRelease(starting: false)
    guard pending.check(sample(.idle, button: .pending)) == .press else { return bad("pending pressed") }
    // An idle label is never pressed.
    var idleLabel = MicRelease(starting: false)
    for _ in 0..<8 { guard idleLabel.check(sample(.capturing, button: .start)) != .press else { return bad("idle label pressed") } }
    // Expand voice input: only while capturing, with no mute control, once.
    var expand = MicRelease(starting: false)
    guard expand.check(sample(.capturing, expand: true)) == .wait else { return bad("expand needs two samples") }
    guard expand.check(sample(.capturing, expand: true)) == .expand else { return bad("expand while capturing") }
    expand.expandedOnce()
    for _ in 0..<10 { guard expand.check(sample(.capturing, expand: true)) == .wait else { return bad("expand once") } }
    var calm = MicRelease(starting: false)
    for _ in 0..<5 { guard calm.check(sample(.idle, expand: true)) != .expand else { return bad("expand while idle") } }
    var noButton = MicRelease(starting: false)
    for _ in 0..<5 { guard noButton.check(sample(.capturing, expand: false)) == .wait else { return bad("expand missing") } }
    // Restoring the input.
    func device(_ id: UInt32, _ uid: String, builtIn: Bool = false, input: Bool = true) -> InputDevice {
      InputDevice(id: id, uid: uid, builtIn: builtIn, hasInput: input)
    }
    let cable: UInt32 = 5
    let devices = [device(1, "BuiltIn", builtIn: true), device(5, "BlackHole"), device(7, "AirPods")]
    guard InputRestore.decide(saved: "AirPods", current: cable, cable: cable, devices: devices) == .saved(7) else { return bad("restore saved") }
    guard InputRestore.decide(saved: "Gone", current: cable, cable: cable, devices: devices) == .builtIn(1) else { return bad("saved device gone") }
    guard InputRestore.decide(saved: InputRestore.builtInMarker, current: cable, cable: cable, devices: devices) == .builtIn(1) else { return bad("cable was already input") }
    guard InputRestore.decide(saved: "AirPods", current: 7, cable: cable, devices: devices) == .keptChoice else { return bad("other input chosen") }
    guard InputRestore.decide(saved: "AirPods", current: 1, cable: nil, devices: devices) == .unavailable else { return bad("cable discovery failed") }
    guard InputRestore.decide(saved: "AirPods", current: 1, cable: nil, currentIsKnownOther: true, devices: devices) == .keptChoice else { return bad("known other input without cable discovery") }
    guard InputRestore.decide(saved: "AirPods", current: 0, cable: cable, devices: devices) == .unavailable else { return bad("default-input read failed") }
    guard InputRestore.decide(saved: nil, current: cable, cable: cable, devices: devices) == .nothing else { return bad("nothing saved") }
    guard InputRestore.decide(saved: "AirPods", current: cable, cable: cable, devices: [device(5, "BlackHole"), device(7, "AirPods", input: false)]) == .unavailable else { return bad("no built-in mic") }
    guard InputRestore.decide(saved: "AirPods", current: cable, cable: cable, devices: [device(1, "BuiltIn", builtIn: true), device(7, "AirPods", input: false)]) == .builtIn(1) else { return bad("saved without input") }
    guard InputRestore.decide(saved: "BlackHole", current: cable, cable: cable, devices: devices) == .builtIn(1) else { return bad("never back to the cable") }
    for word in InputRestore.Outcome.allLines { guard !word.contains("\u{2013}"), !word.contains("\u{2014}") else { return bad("dash in trace") } }
    guard !Model.waitingNotice.contains("\u{2013}"), !Model.waitingNotice.contains("\u{2014}"), !Model.restoreFailedNotice.contains("\u{2013}"), !Model.restoreFailedNotice.contains("\u{2014}") else { return bad("dash in notice") }
    return testReleaseWatch(bad)
  }

  // The timing part, on injected readers and a tiny interval.
  private func testReleaseWatch(_ bad: (String) -> Bool) -> Bool {
    // One watch at a time, confirmed after the step says so, done runs once.
    let watch = ReleaseWatch()
    var steps = 0, done = 0, replaced = 0
    watch.start(every: .milliseconds(5), step: { steps += 1; return steps >= 3 }, done: { done += 1 })
    guard watch.active else { return bad("watch active") }
    pump(0.25)
    guard done == 1, steps == 3, !watch.active else { return bad("watch runs once (\(steps), \(done))") }
    watch.start(every: .milliseconds(5), step: { false }, done: { replaced += 100 })
    watch.start(every: .milliseconds(5), step: { true }, done: { replaced += 1 })
    pump(0.15)
    guard replaced == 1 else { return bad("second watch replaces the first (\(replaced))") }
    var after = 0
    watch.start(every: .milliseconds(5), step: { after += 1; return false }, done: { after += 1000 })
    pump(0.05)
    watch.cancel()
    let seen = after
    pump(0.1)
    guard after == seen, after < 1000, !watch.active else { return bad("cancel stops the watch") }
    // Listening on simulated readers. Unknown never confirms; a stop is confirmed only by idle held for 2 s.
    // The fake clock moves 0.125 s per look, so a 4 second window takes milliseconds.
    func fastListening() -> (Listening, () -> TimeInterval) {
      let l = Listening()
      l.sandboxed = true
      l.runningReader = { true }
      l.finishStep = .milliseconds(2)
      var tick = 0.0
      l.clock = { tick += 0.125; return tick }
      return (l, { tick })
    }
    let (l, _) = fastListening()
    var capture = Capture.unknown
    l.captureReader = { capture }
    var reports: [String] = []
    l.report = { reports.append($0) }
    var answered: [Bool] = []
    l.finish(force: true) { answered.append($0) }
    pump(1)
    guard answered == [false], !l.stopping else { return bad("unknown answers not stopped (\(answered))") }
    guard reports.last != Model.waitingNotice else { return bad("finish must not show the waiting notice itself") }
    var released = 0
    l.watchRelease(every: .milliseconds(5)) { released += 1 }
    pump(0.3)
    guard released == 0, l.watch.active else { return bad("keeps waiting on unknown") }
    capture = .capturing
    pump(0.3)
    guard released == 0 else { return bad("keeps waiting while capturing") }
    capture = .idle
    pump(0.5)
    guard released == 1, !l.watch.active, !l.managed else { return bad("released once capture is idle (\(released))") }
    // Phone voice coming back on (remote start) cancels the watch before it can restore.
    capture = .unknown
    l.finish(force: true) { _ in }
    pump(1)
    var late = 0
    l.watchRelease(every: .milliseconds(5)) { late += 1 }
    l.start(remote: true)
    capture = .idle
    pump(0.5)
    guard late == 0, !l.watch.active else { return bad("phone voice coming back cancels the watch (\(late))") }
    l.work?.cancel()
    // A hotkey start is the person's own: it must never strand the input on the cable. The watch keeps running.
    capture = .unknown
    l.finish(force: true) { _ in }
    pump(1)
    var hotkey = 0
    l.watchRelease(every: .milliseconds(5)) { hotkey += 1 }
    l.start(remote: false)
    guard l.watch.active else { return bad("hotkey start must not cancel the watch") }
    capture = .idle
    pump(0.5)
    guard hotkey == 1, !l.watch.active else { return bad("input comes back once Skydive stops after a hotkey start (\(hotkey))") }
    l.work?.cancel()
    // A hotkey (toggle or start) while finish() is still confirming does not drop its completion.
    capture = .unknown
    var during: [Bool] = []
    l.finish(force: true) { during.append($0) }
    guard l.stopping else { return bad("finish is confirming") }
    l.toggle()
    l.start(remote: false)
    guard l.stopping else { return bad("a hotkey must not cancel the confirming stop") }
    pump(1)
    guard during == [false], !l.stopping else { return bad("completion survives a hotkey during finish (\(during))") }
    // The evidence case end to end, on the real clock: no mic button, CoreAudio idle: stopped, but only after
    // the 2 s hold, and still inside finish()'s 4 s window.
    let e = Listening()
    e.sandboxed = true
    e.runningReader = { true }
    e.captureReader = { .idle }
    var stopped: [Bool] = []
    let started = Date()
    e.finish(force: true) { stopped.append($0) }
    pump(1.5)
    guard stopped.isEmpty else { return bad("idle confirmed before 2 s") }
    pump(2)
    let took = Date().timeIntervalSince(started)
    guard stopped == [true], took < 4 else { return bad("evidence answers stopped inside the window (\(stopped))") }
    // A Skydive that is still connecting (idle for 1.5 s, then capturing) never gets the Mac mic.
    let (c, now) = fastListening()
    var connecting = Capture.idle
    c.captureReader = { connecting = now() > 1.6 ? .capturing : .idle; return connecting }
    var connectingAnswer: [Bool] = []
    c.finish(force: true) { connectingAnswer.append($0) }
    pump(1)
    guard connectingAnswer == [false] else { return bad("a connecting Skydive was called stopped (\(connectingAnswer))") }
    // Launch recovery: waits for Skydive, restores once it is idle, never when unknown.
    var restores = 0, lines: [String] = []
    var launchTick = 0.0
    func recover(running: @escaping () -> Bool, claimed: Bool = true, capture: @escaping () -> Capture, outcome: InputRestore.Outcome = .saved(1)) {
      Model.releaseAtLaunch(
        running: running, claimed: { claimed }, capture: capture, every: .milliseconds(5),
        clock: { launchTick += 0.5; return launchTick },
        restore: { restores += 1; return outcome }, log: { lines.append($0) })
    }
    recover(running: { false }, capture: { .unknown })
    guard restores == 1, lines.last == "mic restored" else { return bad("launch restore when Skydive closed") }
    recover(running: { false }, claimed: false, capture: { .idle })
    guard restores == 1 else { return bad("launch restore needs a saved input") }
    var launchCapture = Capture.unknown
    recover(running: { true }, capture: { launchCapture })
    pump(0.3)
    guard restores == 1, Model.launchWatch.active else { return bad("launch waits on unknown") }
    launchCapture = .capturing
    pump(0.2)
    guard restores == 1 else { return bad("launch waits while capturing") }
    launchCapture = .idle
    pump(0.3)
    guard restores == 2, !Model.launchWatch.active else { return bad("launch restores once idle (\(restores))") }
    launchCapture = .unknown
    recover(running: { true }, capture: { launchCapture })
    Model.launchWatch.cancel()
    launchCapture = .idle
    pump(0.2)
    guard restores == 2 else { return bad("cancel stops the launch watch") }
    Model.launchWatch.cancel()
    return true
  }
}

// MARK: QA fix pass. Fake audio and fake Skydive readers only: nothing real is read, pressed or changed.

/// A stand-in for the Mac's input device and Pairhop's claim on it.
@MainActor private final class FakeMic {
  var claimed = false
  var cableCurrent = false
  var noInput = false
  var inputReadFailed = false
  var restores = 0
  var activations = 0
  func io() -> MicIO {
    MicIO(
      claimed: { self.claimed }, holdsCable: { self.claimed && self.cableCurrent && !self.inputReadFailed },
      needsMuteConfirmation: { self.claimed && (self.cableCurrent || self.inputReadFailed) },
      restore: {
        self.restores += 1
        guard self.claimed else { return .nothing }
        guard !self.inputReadFailed else { return .unavailable }
        guard self.cableCurrent else { self.claimed = false; return .keptChoice }
        if self.noInput { return .unavailable }
        self.claimed = false
        self.cableCurrent = false
        return .saved(1)
      },
      activate: { self.activations += 1; self.claimed = true; self.cableCurrent = true; return true })
  }
}

@MainActor private final class FakeSkydive {
  var capture = Capture.unknown
  var button: Listening.Action?
}

@MainActor extension Model {
  /// A model whose mic glue runs for real against fakes. `sandboxed` keeps Skydive and the keyboard untouched.
  private func micHarness(stored: String? = followupOld) -> (Model, FakeMic, FakeSkydive, LaunchLog) {
    let (m, _, log) = followupHarness(stored: stored)
    let mic = FakeMic()
    let sky = FakeSkydive()
    m.useMic(mic.io())
    m.listening.sandboxed = true
    m.listening.runningReader = { true }
    m.listening.captureReader = { sky.capture }
    m.listening.buttonReader = { sky.button.map { ($0, AXUIElementCreateSystemWide()) } }
    m.listening.cableReader = { mic.cableCurrent }
    m.listening.startStep = .milliseconds(2)
    m.listening.finishStep = .milliseconds(2)
    var tick = 0.0
    m.listening.clock = { tick += 0.125; return tick }
    m.releaseWatchEvery = .milliseconds(5)
    m.restoreRetryEvery = .milliseconds(20)
    m.listening.report = { [weak m] text in m?.notice = text }
    return (m, mic, sky, log)
  }

  private func testPrivateSkydiveStatus() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL private Skydive status: " + label); return false }
    let (m, mic, sky, log) = micHarness(stored: nil)
    defer { m.stop() }
    m.displayProvider = { [701] }
    m.popoverOpen = true
    m.pairhopStatusInterval = .milliseconds(10)
    m.pairXR()
    m.share(true)
    guard let helper = m.child, let pipe = log.pipes.last else { return bad("fixture helper did not start") }
    func take(_ line: String) { _ = m.take(line, from: helper) }
    take("ready R1:synthetic-self-test")
    take("session 127.0.0.1")
    take("ph-start 1")
    guard drained(pipe).isEmpty else { return bad("helper supplies initial idle") }

    sky.button = .stop
    sky.capture = .capturing
    take("voice 1")
    pump(0.16)
    guard drained(pipe) == "ph-skydive 1 starting\nph-skydive 1 listening\n" else {
      return bad("start and listening did not follow stable capture")
    }
    if #available(macOS 14.2, *) {
      sky.capture = .unknown
      pump(0.04)
      guard drained(pipe) == "ph-skydive 1 unconfirmed\n" else {
        return bad("unavailable capture remained marked listening")
      }
      sky.capture = .idle
      pump(0.04)
      guard drained(pipe) == "ph-skydive 1 idle\n" else {
        return bad("stale Mute button overrode inactive capture")
      }
      sky.capture = .capturing
      pump(0.06)
      guard drained(pipe) == "ph-skydive 1 unconfirmed\nph-skydive 1 listening\n" else {
        return bad("regained capture was not rechecked")
      }
    }

    take("ph-end 1")
    take("session -")
    guard mic.cableCurrent, drained(pipe).isEmpty else { return bad("status or input leaked on disconnect") }
    sky.capture = .idle
    sky.button = .start
    pump(0.16)
    guard !mic.claimed, !mic.cableCurrent, mic.restores == 1, drained(pipe).isEmpty else {
      return bad("disconnect did not restore original input after verified stop")
    }

    take("session 127.0.0.1")
    take("ph-start 2")
    m.listening.startStep = .milliseconds(100)
    let previousPresses = m.listening.presses
    take("voice 1")
    pump(0.12)
    guard drained(pipe) == "ph-skydive 2 starting\n", mic.cableCurrent else {
      return bad("second session must begin a new mic startup")
    }
    take("ph-end 2")
    take("session -")
    pump(0.55)
    guard !mic.cableCurrent, !mic.claimed, m.listening.presses == previousPresses, drained(pipe).isEmpty else {
      return bad("disconnect during route settling restarted Skydive or kept the input")
    }
    return true
  }

  private func testPrivateSkydiveLocalStop() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL private Skydive local stop: " + label); return false }
    for action: Listening.Action in [.pending, .stop] {
      let (m, mic, sky, log) = micHarness(stored: nil)
      defer { m.stop() }
      m.displayProvider = { [701] }
      m.popoverOpen = true
      m.pairhopStatusInterval = .milliseconds(10)
      m.listening.startStep = .milliseconds(100)
      m.pairXR()
      m.share(true)
      guard let helper = m.child, let pipe = log.pipes.last else { return bad("fixture helper did not start") }
      func take(_ line: String) { _ = m.take(line, from: helper) }
      take("ready R1:synthetic-self-test")
      take("session 127.0.0.1")
      take("ph-start 1")
      sky.button = action
      sky.capture = .capturing
      take("voice 1")
      pump(0.12)
      guard drained(pipe) == "ph-skydive 1 starting\n" else { return bad("fixture did not reach startup") }

      m.listening.toggle()
      guard drained(pipe) == "ph-skydive 1 unconfirmed\n", m.listening.presses == 1 else {
        return bad("hotkey cancellation left startup active")
      }
      sky.button = .start
      sky.capture = .idle
      pump(0.16)
      guard drained(pipe) == "ph-skydive 1 idle\n", m.voice, mic.cableCurrent, m.listening.presses == 1 else {
        return bad("local stop did not settle to idle while keeping device voice on")
      }
    }
    return true
  }

  private func testPrivateSkydiveHotkeyRestart() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL private Skydive hotkey restart: " + label); return false }
    let (m, mic, sky, log) = micHarness(stored: nil)
    defer { m.stop() }
    m.displayProvider = { [701] }
    m.popoverOpen = true
    m.pairhopStatusInterval = .milliseconds(10)
    m.listening.startStep = .milliseconds(20)
    m.pairXR()
    m.share(true)
    guard let helper = m.child, let pipe = log.pipes.last else { return bad("fixture helper did not start") }
    func take(_ line: String) { _ = m.take(line, from: helper) }
    take("ready R1:synthetic-self-test")
    take("session 127.0.0.1")
    take("ph-start 1")
    _ = drained(pipe)

    sky.button = .stop
    sky.capture = .capturing
    take("voice 1")
    pump(0.4)
    guard drained(pipe) == "ph-skydive 1 starting\nph-skydive 1 listening\n" else { return bad("initial listening") }
    func hotkeyStop() -> Bool {
      m.listening.toggle()
      sky.button = .start
      sky.capture = .idle
      pump(0.1)
      return drained(pipe) == "ph-skydive 1 unconfirmed\nph-skydive 1 idle\n"
    }
    guard hotkeyStop() else { return bad("hotkey stop") }

    // A Mute button without capture (where CoreAudio can say) is not listening.
    let presses = m.listening.presses
    m.listening.toggle()
    sky.button = .stop
    if #available(macOS 14.2, *) {
      sky.capture = .unknown
      pump(0.2)
      guard drained(pipe) == "ph-skydive 1 starting\n" else { return bad("unverified restart") }
      sky.capture = .capturing
      pump(0.3)
      guard drained(pipe) == "ph-skydive 1 listening\n" else { return bad("verified restart") }
    } else {
      pump(0.4)
      guard drained(pipe) == "ph-skydive 1 starting\nph-skydive 1 listening\n" else { return bad("verified restart") }
    }
    guard m.listening.presses == presses, mic.cableCurrent else { return bad("restart pressed or moved the input") }

    // The hotkey again during the check cancels it.
    guard hotkeyStop() else { return bad("second hotkey stop") }
    m.listening.toggle()
    sky.button = .stop
    sky.capture = .capturing
    pump(0.03)
    guard drained(pipe) == "ph-skydive 1 starting\n" else { return bad("second restart") }
    guard hotkeyStop() else { return bad("cancel during restart") }
    pump(0.2)
    guard drained(pipe).isEmpty else { return bad("cancelled restart came back") }

    // A short pulse is not listening, and Start is pressed only once.
    let before = m.listening.presses
    m.listening.toggle()
    pump(0.05)
    sky.button = .stop
    sky.capture = .capturing
    pump(0.03)
    sky.button = .start
    sky.capture = .idle
    pump(1.2)
    guard drained(pipe) == "ph-skydive 1 starting\nph-skydive 1 unconfirmed\n", m.listening.presses == before + 1 else {
      return bad("pulse reported listening or pressed twice")
    }
    return true
  }

  private func testPrivateSkydiveSyncOff() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL private Skydive sync off: " + label); return false }
    let (m, mic, sky, log) = micHarness(stored: nil)
    defer { m.stop() }
    m.displayProvider = { [701] }
    m.popoverOpen = true
    m.pairhopStatusInterval = .milliseconds(50)
    m.listening.startStep = .milliseconds(5)
    m.autoListen = false
    m.pairXR()
    m.share(true)
    guard let helper = m.child, let pipe = log.pipes.last else { return bad("fixture helper did not start") }
    func take(_ line: String) { _ = m.take(line, from: helper) }
    take("ready R1:synthetic-self-test")
    take("session 127.0.0.1")
    take("ph-start 1")
    sky.button = .stop
    sky.capture = .capturing
    pump(0.15)
    guard drained(pipe).isEmpty else { return bad("reported a turn before voice") }

    sky.button = .start
    sky.capture = .unknown
    take("voice 1")
    if #available(macOS 14.2, *) {
      guard drained(pipe) == "ph-skydive 1 unconfirmed\n" else { return bad("unverifiable was not unconfirmed at once") }
      pump(0.15)
      guard drained(pipe).isEmpty, m.listening.presses == 0, m.listening.menuPresses == 0 else {
        return bad("unverifiable turn changed or pressed something")
      }
      sky.capture = .idle
      pump(0.15)
      guard drained(pipe) == "ph-skydive 1 idle\n" else { return bad("verified idle") }
    } else {
      pump(0.15)
      guard drained(pipe).isEmpty, m.listening.presses == 0 else { return bad("initial idle button") }
    }

    // The person's own hotkey start: one Start press, listening only once capture is stable.
    m.listening.toggle()
    pump(0.02)
    sky.button = .stop
    sky.capture = .capturing
    pump(0.25)
    guard drained(pipe) == "ph-skydive 1 unconfirmed\nph-skydive 1 listening\n", m.listening.presses == 1 else {
      return bad("hotkey start not reported")
    }
    // A menu-only Skydive has no button.
    sky.button = nil
    pump(0.15)
    if #available(macOS 14.2, *) {
      guard drained(pipe).isEmpty else { return bad("capture without a button dropped") }
    } else {
      _ = drained(pipe)
    }
    mic.cableCurrent = false
    pump(0.15)
    guard drained(pipe) == "ph-skydive 1 unconfirmed\n" else { return bad("route loss") }
    mic.cableCurrent = true
    sky.button = .stop
    pump(0.25)
    guard drained(pipe) == "ph-skydive 1 listening\n" else { return bad("route regained") }

    // Voice off: never idle until the stop is verified.
    sky.button = nil
    sky.capture = .unknown
    take("voice 0")
    pump(0.3)
    guard drained(pipe) == "ph-skydive 1 unconfirmed\n" else { return bad("idle before the stop was confirmed") }
    sky.button = .start
    sky.capture = .idle
    pump(0.6)
    guard drained(pipe) == "ph-skydive 1 idle\n" else { return bad("confirmed stop not reported") }

    // A stop confirmed by the Start label alone still ends the turn.
    if #available(macOS 14.2, *) {
      sky.capture = .unknown
      take("voice 1")
      take("voice 0")
      pump(0.6)
      guard drained(pipe) == "ph-skydive 1 unconfirmed\nph-skydive 1 idle\n" else {
        return bad("ended turn stayed unconfirmed")
      }
    }

    // Sync turned off mid-voice with a stop that could not be confirmed, then listening again.
    m.autoListen = true
    sky.button = .stop
    sky.capture = .capturing
    take("voice 1")
    pump(0.3)
    guard drained(pipe) == "ph-skydive 1 starting\nph-skydive 1 listening\n" else { return bad("sync on start") }
    sky.button = nil
    sky.capture = .unknown
    m.autoListen = false
    pump(0.6)
    guard drained(pipe) == "ph-skydive 1 unconfirmed\n", !m.listening.stopping else {
      return bad("unfinished stop after sync off")
    }
    sky.button = .stop
    sky.capture = .capturing
    pump(0.3)
    guard drained(pipe) == "ph-skydive 1 listening\n" else { return bad("no recovery after sync off") }
    return true
  }

  private func testPrivateSkydiveHotkeyDuringRelease() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL private Skydive hotkey during release: " + label); return false }
    let (m, mic, sky, log) = micHarness(stored: nil)
    defer { m.stop() }
    m.displayProvider = { [701] }
    m.popoverOpen = true
    m.pairhopStatusInterval = .milliseconds(10)
    m.listening.startStep = .milliseconds(20)
    m.pairXR()
    m.share(true)
    guard let helper = m.child, let pipe = log.pipes.last else { return bad("fixture helper did not start") }
    func take(_ line: String) { _ = m.take(line, from: helper) }
    take("ready R1:synthetic-self-test")
    take("session 127.0.0.1")
    take("ph-start 1")
    sky.button = .stop
    sky.capture = .capturing
    take("voice 1")
    pump(0.4)
    _ = drained(pipe)

    sky.button = nil
    sky.capture = .unknown
    take("voice 0")
    pump(0.6)
    guard drained(pipe) == "ph-skydive 1 unconfirmed\n", m.listening.watch.active else { return bad("release did not wait") }
    // The person's own start: the phone's ended turn never reports it.
    m.listening.toggle()
    sky.button = .stop
    sky.capture = .capturing
    pump(0.2)
    guard drained(pipe).isEmpty else { return bad("own session reported to the viewer") }
    m.listening.toggle()
    sky.button = nil
    sky.capture = .idle
    pump(0.6)
    guard drained(pipe) == "ph-skydive 1 idle\n", !mic.claimed else { return bad("status stayed stale after release") }
    return true
  }

  fileprivate func testQAFixes() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL qa fixes: " + label); return false }
    var passed = testPrivateSkydiveStatus() && testPrivateSkydiveLocalStop() && testPrivateSkydiveHotkeyRestart()
      && testPrivateSkydiveHotkeyDuringRelease()
      && testPrivateSkydiveSyncOff()
    func run(_ block: @MainActor () -> Bool) { if !block() { passed = false } }
    let site = pairhopSite.absoluteString
    let key = String(repeating: "B", count: 43)

    // A short opening pulse is not a successful start. Never reopen a muted mic.
    run {
      let (m, _, sky, _) = micHarness()
      m.startTrustedListener()
      var ready = 0
      m.listening.ready = { ready += 1 }
      var samples = 0
      var pulsed = false
      m.listening.buttonReader = { [weak m] in
        samples += 1
        let pulse = m?.listening.presses == 1 && !pulsed
        pulsed = pulsed || pulse
        let action: Listening.Action = pulse ? .stop : .start
        return (action, AXUIElementCreateSystemWide())
      }
      sky.capture = .capturing
      m.event("voice 1")
      pump(0.35)
      guard pulsed, samples >= 5, ready == 0, m.listening.presses == 1 else { return bad("brief startup or muted again") }
      m.stop()
      return true
    }
    run {
      let (m, _, sky, _) = micHarness()
      m.startTrustedListener()
      var ready = 0
      m.listening.ready = { ready += 1 }
      sky.button = .stop
      sky.capture = .capturing
      m.event("voice 1")
      pump(0.25)
      guard ready == 1, m.listening.presses == 0 else { return bad("stable capture acknowledged once") }
      m.stop()
      return true
    }
    run {
      let (m, _, sky, _) = micHarness()
      m.startTrustedListener()
      sky.button = .start
      var reads = 0
      var ready = 0
      m.listening.ready = { ready += 1 }
      m.listening.cableReader = { reads += 1; return true }
      m.listening.startStep = .milliseconds(100)
      m.event("voice 1")
      pump(0.12)
      guard reads > 0, reads < 5 else { return bad("expected route settling") }
      m.event("voice 0")
      pump(0.45)
      guard ready == 0, m.listening.presses == 0 else { return bad("mute during startup must cancel start") }
      m.stop()
      return true
    }
    if #available(macOS 14.2, *) {
      run {
        let (m, _, sky, _) = micHarness()
        m.startTrustedListener()
        var ready = 0
        var reads = 0
        m.listening.ready = { ready += 1 }
        sky.button = .stop
        m.listening.captureReader = {
          reads += 1
          return reads == 1 ? .capturing : .idle
        }
        m.event("voice 1")
        pump(0.35)
        guard reads >= 4, ready == 0, m.listening.presses == 0 else { return bad("stale Mute label with idle audio") }
        m.stop()
        return true
      }
    }
    run {
      let (m, _, sky, _) = micHarness()
      m.startTrustedListener()
      sky.button = .stop
      m.event("voice 1")
      m.event("voice 0")
      let muted = m.listening.presses
      m.event("voice 1")
      m.listening.startStep = .milliseconds(30)
      pump(0.05)
      sky.button = .start
      pump(0.25)
      guard muted == 1, m.listening.presses == muted + 1 else { return bad("quick explicit unmute after a pending stop") }
      m.stop()
      return true
    }
    for routeLost in [false, true] {
      run {
        let (m, mic, sky, _) = micHarness()
        m.startTrustedListener()
        var ready = 0
        m.listening.ready = { ready += 1 }
        sky.button = .start
        m.event("voice 1")
        pump(0.06)
        guard m.listening.presses == 1 else { return bad("start before cancellation") }
        sky.button = .pending
        if routeLost { mic.cableCurrent = false } else { m.event("voice 0") }
        pump(0.12)
        guard ready == 0, m.listening.presses == 2 else { return bad("cancel pending start on mute or route loss") }
        m.stop()
        return true
      }
    }
    // Item 8 glue: End -> finishListening -> watchRelease -> releaseInput.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("session trusted")
      m.event("voice 1")
      guard mic.claimed, mic.cableCurrent, mic.activations == 1 else { return bad("phone voice claims the cable") }
      sky.capture = .unknown
      m.endSession()
      pump(0.6)
      guard m.listening.watch.active, mic.claimed, m.notice == Model.waitingNotice else { return bad("End with Skydive unconfirmed keeps the cable and says so (\(m.notice))") }
      sky.capture = .idle
      pump(0.8)
      guard !mic.claimed, mic.restores >= 1, m.notice.isEmpty, !m.listening.watch.active else { return bad("the input comes back once Skydive stops") }
      guard m.listening.presses == 0 else { return bad("nothing pressed with no control on screen") }
      m.stop()
      return true
    }
    // End with Skydive already idle: back at once (after the 2 s hold), nothing pressed.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .idle
      m.endSession()
      pump(0.6)
      guard !mic.claimed, m.notice.isEmpty else { return bad("End with idle Skydive restores") }
      m.stop()
      return true
    }
    // A visible Mute is pressed first (Skydive was started by its own button while the phone was the mic).
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .capturing
      sky.button = .stop
      m.event("voice 0")
      pump(0.3)
      guard m.listening.presses >= 1, mic.claimed else { return bad("mute pressed, cable kept while capturing") }
      m.stop()
      return true
    }
    // Quit during a wait cancels it and leaves the cable for launch recovery.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .unknown
      m.event("voice 0")
      pump(0.6)
      guard m.listening.watch.active else { return bad("quit: a wait is pending") }
      var quitDone = 0
      _ = m.quit { quitDone += 1 }
      pump(0.8)
      sky.capture = .idle
      pump(0.5)
      guard !m.listening.watch.active, mic.claimed else { return bad("quit during a wait leaves the cable and stops watching") }
    return true
    }
    // Hotkey during a wait: the watch keeps running, stops pressing Mute, and the input comes back after Skydive stops.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .unknown
      m.event("voice 0")
      pump(0.6)
      guard m.listening.watch.active else { return bad("hotkey: a wait is pending") }
      m.listening.toggle()
      guard m.listening.watch.active, mic.claimed else { return bad("a hotkey start must not cancel the wait") }
      // The person's own Skydive session: a mute control is on screen and capturing. The watch must not press it.
      sky.capture = .capturing
      sky.button = .stop
      let before = m.listening.presses
      pump(0.3)
      guard m.listening.presses == before, mic.claimed else { return bad("the watch pressed Mute in the person's own session") }
      // They stop it themselves: idle label, no capture.
      sky.button = .start
      sky.capture = .idle
      pump(0.6)
      guard !mic.claimed, !m.listening.watch.active else { return bad("input restored after the person's own stop") }
      m.stop()
      return true
    }
    // Hotkey during finish()'s first seconds: ignored, and the completion still starts the watch.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .unknown
      m.event("voice 0")
      guard m.listening.stopping else { return bad("finish is confirming") }
      m.listening.toggle()
      m.listening.start(remote: false)
      guard m.listening.stopping else { return bad("hotkey cancelled the confirming stop") }
      pump(0.6)
      guard !m.listening.stopping, m.listening.watch.active, mic.claimed else { return bad("never on the cable with nothing watching") }
      m.stop()
      return true
    }
    run {
      let (m, mic, sky, _) = micHarness(stored: nil)
      m.running = true
      m.event("session 127.0.0.1")
      m.event("xr-client aura")
      m.autoListen = false
      m.event("voice 1")
      guard m.auraActive, mic.claimed else { return bad("XR voice claims the cable") }
      let initialRestores = mic.restores
      let initialPresses = m.listening.presses
      mic.inputReadFailed = true
      sky.button = .stop
      sky.capture = .capturing
      m.event("session -")
      pump(0.3)
      guard mic.claimed, mic.restores == initialRestores, m.listening.presses == initialPresses,
            m.micRecoveryNotice == Model.waitingNotice
      else { return bad("XR disconnect with unreadable input must wait without switching or pressing") }
      mic.inputReadFailed = false
      pump(0.2)
      guard m.listening.presses == initialPresses + 1, mic.restores == initialRestores
      else { return bad("Skydive must confirm mute after the cable is found") }
      sky.button = .start
      sky.capture = .idle
      pump(0.3)
      guard !mic.claimed, m.micRecoveryNotice == nil else { return bad("XR disconnect restores after confirmed mute") }
      m.stop()
      return true
    }
    // Phone voice coming back during a wait cancels it; no restore behind the live phone.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .unknown
      m.event("voice 0")
      pump(0.6)
      m.event("voice 1")
      sky.capture = .idle
      pump(0.6)
      guard !m.listening.watch.active, mic.claimed, mic.cableCurrent else { return bad("voice back on cancels the wait") }
      m.stop()
      return true
    }
    // Item 3: no input to go back to. Keep retrying while the cable is the input; never press Mute for a leftover claim.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      mic.noInput = true
      sky.capture = .idle
      m.event("voice 0")
      pump(0.6)
      guard mic.claimed, m.notice == Model.restoreFailedNotice, m.restoreRetry.active else { return bad("no input: notice and retry") }
      // A mic is plugged back in: the retry fixes it by itself.
      mic.noInput = false
      pump(0.3)
      guard !mic.claimed, m.notice.isEmpty, !m.restoreRetry.active else { return bad("retry restores once an input is back") }
      m.stop()
      return true
    }
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      mic.noInput = true
      sky.capture = .idle
      m.event("voice 0")
      pump(0.5)
      guard mic.claimed else { return bad("leftover: claimed") }
      // The person chose their own mic since: the claim is a leftover. A later stop must not press Mute.
      mic.cableCurrent = false
      sky.capture = .capturing
      sky.button = .stop
      let before = m.listening.presses
      m.autoListen = false
      pump(0.5)
      guard m.listening.presses == before else { return bad("a leftover claim pressed Mute in a Skydive on the person's mic") }
      pump(0.2)
      guard !mic.claimed, !m.restoreRetry.active else { return bad("the leftover claim and its retry end once the cable is not the input") }
      m.stop()
      return true
    }
    // Item 3 at launch: still no input, keep trying.
    run {
      var calls = 0, results: [InputRestore.Outcome] = [.unavailable, .unavailable, .saved(1)]
      Model.releaseAtLaunch(
        running: { false }, claimed: { true }, capture: { .idle }, every: .milliseconds(5),
        retryEvery: .milliseconds(10), clock: { 0 },
        restore: { calls += 1; return results.isEmpty ? .saved(1) : results.removeFirst() }, log: { _ in })
      guard calls == 1, Model.launchWatch.active else { return bad("launch: no input keeps trying") }
      pump(0.3)
      return calls == 3 && !Model.launchWatch.active ? true : bad("launch retry reached a restore (\(calls))")
    }
    // Item 6: "use the phone" off while the cable is claimed and current: not handed back without confirmation.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("voice 1")
      sky.capture = .unknown
      mic.restores = 0
      m.automatic = false
      pump(0.5)
      guard mic.claimed, mic.restores == 0 else { return bad("automatic off handed the mic back unconfirmed") }
      sky.capture = .idle
      pump(0.8)
      guard !mic.claimed else { return bad("automatic off restores after the same confirmation") }
      m.stop()
      return true
    }

    // Item 2: the paired card shows the notice, never a "scan a new code" line, and a normal session leaves none.
    run {
      let (m, _, _) = followupHarness()
      m.startTrustedListener()
      guard m.mainScreen == .pairedCard, m.pairedNotice.isEmpty else { return bad("paired card without a notice") }
      m.notice = Model.waitingNotice
      guard m.pairedNotice == Model.waitingNotice else { return bad("paired card shows the mic notice") }
      m.notice = Model.restoreFailedNotice
      guard m.pairedNotice == Model.restoreFailedNotice else { return bad("paired card shows the restore failure") }
      for text in [VerifyFailure.generic, VerifyFailure.couldNotPair, VerifyFailure.wrong.notice, VerifyFailure.timeout.notice, VerifyFailure.left.notice] {
        m.notice = text
        guard m.pairedNotice.isEmpty else { return bad("paired card shows a scan-a-new-code notice") }
      }
      m.stop()
      return true
    }
    run {
      // A code session that ends normally (the phone ends it) and then its helper exits: no failure notice.
      let (m, _, _) = followupHarness(stored: nil)
      m.popoverOpen = true
      m.startPocket()
      let helper = m.child!
      m.event("pocket " + site + "/#pocket=" + key)
      m.event("code 123456")
      m.event("verify entry")
      m.event("session pocket")
      m.event("trust stored")
      m.event("session -")
      m.helperExited(helper)
      guard m.notice.isEmpty, m.paired else { return bad("a normal session left a notice (\(m.notice))") }
      // And a pairing that never joined still says so.
      let (n, _, _) = followupHarness(stored: nil)
      n.popoverOpen = true
      n.startPocket()
      let nh = n.child!
      n.event("pocket " + site + "/#pocket=" + key)
      n.event("verify entry")
      n.helperExited(nh)
      guard n.notice == VerifyFailure.generic else { return bad("a failed pairing keeps its notice") }
      return true
    }
    // Item 8: the paired card's text and what must not show while paired.
    run {
      let (m, _, _) = followupHarness()
      guard Model.pairedHeading == "Paired iPhone", Model.pairedReadyLine == "Ready. Tap Start session on your iPhone.",
        Model.pairedStartingLine == "Getting ready…"
      else { return bad("paired card copy") }
      m.menuHeight = 650
      guard m.mainScreen == .pairedCard, m.pairedStatusLine == Model.pairedStartingLine else { return bad("getting ready line") }
      m.opened()
      guard m.mainScreen == .pairedCard, m.pairedStatusLine == Model.pairedReadyLine, m.qr == nil, !m.pocket else { return bad("ready line") }
      m.endSession()
      guard m.ended, m.mainScreen == .pairedCard else { return bad("after End the card, not Session closed") }
      m.event("session trusted")
      m.event("session -")
      guard m.mainScreen == .pairedCard else { return bad("after the phone ends") }
      m.helperExited(m.child!)
      guard m.mainScreen == .pairedCard, m.mainScreen != .sessionClosed, m.mainScreen != .pairing else { return bad("after helper exit") }
      m.stop()
      let (u, _, _) = followupHarness(stored: nil)
      u.ended = true
      guard u.mainScreen == .sessionClosed else { return bad("unpaired still says Session closed") }
      guard renderPanel(m, name: "qa-paired") else { return bad("panel renders") }
      return true
    }
    // Item 4: Decline and Disconnect voice while paired bring the listener back.
    run {
      let (m, _, log) = followupHarness()
      m.startTrustedListener()
      m.stop()
      let before = log.args.count
      m.child = Process()
      m.input = Pipe()
      m.pocket = true
      m.verifyingPhone = true
      m.declinePhone()
      guard log.args.count == before + 1, log.args[before].contains("-trusted"), m.trustedListening, !m.pocket,
        m.mainScreen == .pairedCard
      else { return bad("decline while paired restarts the listener") }
      m.stop()
      let (b, _, blog) = followupHarness()
      b.child = Process()
      b.input = Pipe()
      b.browser = true
      b.disconnectBrowser()
      guard blog.args.count == 1, blog.args[0].contains("-trusted"), b.trustedListening, !b.browser, b.mainScreen == .pairedCard
      else { return bad("disconnect voice while paired restarts the listener") }
      b.stop()
      let (u, _, ulog) = followupHarness(stored: nil)
      u.child = Process()
      u.input = Pipe()
      u.browser = true
      u.disconnectBrowser()
      guard ulog.args.isEmpty, u.ended else { return bad("unpaired disconnect starts nothing") }
      return true
    }
    // Gate fix 1: the menu is reopened during a mic install on a paired Mac. When the install ends the
    // listener comes back (exactly one launch), whatever the menu is doing.
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.driver = false
      m.popoverOpen = true
      var release: CheckedContinuation<Void, Never>?
      m.installer = {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in release = c }
        return .installed
      }
      m.installDriver()
      pump(0.1)
      guard m.installingMic, release != nil else { return bad("install did not start") }
      m.dismissed()
      m.opened()
      guard log.args.isEmpty, !m.trustedListening else { return bad("a listener under an install") }
      release?.resume()
      pump(0.4)
      guard !m.installingMic, log.args.count == 1, log.args[0].contains("-trusted"), m.listenerReady, m.mainScreen == .pairedCard
      else { return bad("listener not back after an install with the menu open (\(log.args.count))") }
      m.stop()
      return true
    }
    // Gate fix 2: "use the phone" off, the cable still claimed from the last session, phone voice comes on.
    // The confirmed hand back completes; Skydive is not started on the cable.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.automatic = false
      mic.claimed = true
      mic.cableCurrent = true
      sky.capture = .unknown
      sky.button = .start
      m.event("voice 1")
      guard m.listening.stopping else { return bad("voice on with automatic off: the confirming stop was cancelled") }
      pump(0.8)
      // The idle control is only read: the stop confirms, the Mac mic comes back, nothing is pressed.
      guard m.listening.presses == 0, !mic.claimed, m.notice.isEmpty else { return bad("Skydive was started on the cable or the hand back did not complete (presses \(m.listening.presses), claimed \(mic.claimed))") }
      // With "use the phone" on, voice on still starts Skydive (a visible idle control is pressed).
      let (n, nmic, nsky, _) = micHarness()
      n.startTrustedListener()
      nsky.button = .start
      n.event("voice 1")
      pump(0.4)
      guard nmic.claimed, n.listening.presses >= 1 else { return bad("automatic on no longer starts Skydive") }
      n.stop()
      m.stop()
      return true
    }
    // Gate fix 3: the waiting notice only shows while a release watch really runs.
    run {
      let (m, mic, sky, _) = micHarness()
      m.startTrustedListener()
      m.event("session trusted")
      m.viewOnly = false
      sky.capture = .unknown
      m.event("stop-listening 7")
      guard m.listening.stopping else { return bad("a phone stop request starts a confirming stop") }
      pump(0.6)
      guard !m.listening.watch.active, !mic.claimed, m.notice != Model.waitingNotice else { return bad("waiting notice with no release watch (\(m.notice))") }
      m.stop()
      // And with the cable held it does show, and clears.
      let (h, hmic, hsky, _) = micHarness()
      h.startTrustedListener()
      h.event("voice 1")
      hsky.capture = .unknown
      h.event("voice 0")
      pump(0.6)
      guard h.notice == Model.waitingNotice, h.listening.watch.active else { return bad("notice while watching") }
      hsky.capture = .idle
      pump(0.8)
      guard h.notice.isEmpty, !hmic.claimed else { return bad("notice clears") }
      h.stop()
      return true
    }
    // Item 5: voice setup.
    run {
      let (m, _, log) = followupHarness()
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = false
      m.startTrustedListener()
      m.event("session trusted")
      m.beginVoiceSetup()
      guard !m.voiceSetup, !m.canBeginVoiceSetup, m.connected, log.args.count == 1 else { return bad("no voice setup during a live session") }
      m.stop()
      m.startTrustedListener()
      guard m.canBeginVoiceSetup else { return bad("voice setup possible when idle") }
      m.beginVoiceSetup()
      guard m.voiceSetup, m.child == nil else { return bad("voice setup steps in") }
      m.stop()
      guard !m.voiceSetup else { return bad("stop leaves voiceSetup stale") }
      // Behind the steps nothing starts: unlock, a display change, a listener call.
      m.startTrustedListener()
      m.beginVoiceSetup()
      let count = log.args.count
      m.displayProvider = { [1] }
      m.displayDebounce = 0.02
      m.screenDidUnlock()
      m.displaysChanged()
      m.startTrustedListener()
      pump(0.2)
      guard m.voiceSetup, log.args.count == count, m.child == nil, !m.trustedListening else { return bad("a listener started behind the voice steps") }
      // The menu closes: the card's listener comes back.
      m.dismissed()
      guard !m.voiceSetup, log.args.count == count + 1, m.trustedListening else { return bad("closing the menu brings the listener back") }
      m.stop()
      // The steps finish while the menu is open: the card and a listener come back.
      m.popoverOpen = true
      m.startTrustedListener()
      m.beginVoiceSetup()
      m.skydiveOK = true
      m.driver = true
      m.accessOK = true
      let again = log.args.count
      m.voiceSetupProgress()
      guard !m.voiceSetup, log.args.count == again + 1, m.listenerReady, m.mainScreen == .pairedCard else { return bad("finishing voice setup brings the listener back") }
      m.stop()
      return true
    }
    return passed
  }
}

// MARK: Opening Skydive on unmute. Fake apps only: nothing is launched or pressed.

@MainActor private final class FakeApps {
  var installed: Set<SkydiveApps.App> = [.chatGPT, .skydive]
  var running: Set<SkydiveApps.App> = []
  var hidden: Set<SkydiveApps.App> = []
  var opened: [SkydiveApps.App] = []
  var activated: [SkydiveApps.App] = []
  var fails = false
  /// Holds the Skydive launch open until `release` is resumed.
  var hold = false
  var release: CheckedContinuation<Void, Never>?
  func control() -> SkydiveApps {
    SkydiveApps(
      url: { self.installed.contains($0) ? URL(fileURLWithPath: "/nonexistent/fake.app") : nil },
      running: { self.running.contains($0) },
      hidden: { self.hidden.contains($0) },
      open: { app, _, activate in
        self.opened.append(app)
        if activate { self.activated.append(app) }
        if app == .skydive {
          if self.hold { await withCheckedContinuation { self.release = $0 } }
          if self.fails { return false }
        }
        self.running.insert(app)
        self.hidden.remove(app)
        return true
      })
  }
}

@MainActor extension Model {
  fileprivate func testSkydiveLaunch() -> Bool {
    func bad(_ label: String) -> Bool { print("FAIL skydive launch: " + label); return false }
    var passed = true
    func run(_ block: @MainActor () -> Bool) { if !block() { passed = false } }
    var lines: [String] = []
    func harness() -> (Model, FakeMic, FakeSkydive, LaunchLog, FakeApps) {
      let (m, mic, sky, log) = micHarness()
      let apps = FakeApps()
      m.listening.apps = apps.control()
      m.listening.runningReader = { apps.running.contains(.skydive) }
      m.traceSink = { lines.append($0) }
      m.viewOnly = false
      m.skydiveOK = false
      m.driver = true
      m.accessOK = true
      return (m, mic, sky, log, apps)
    }
    func trusted(_ m: Model) {
      m.startTrustedListener()
      m.event("session trusted")
    }

    // Idle listener: voice stays on for a closed, installed Skydive and nothing is opened.
    run {
      let (m, _, _, log, apps) = harness()
      m.startTrustedListener()
      m.event("voice 1")
      pump(0.1)
      guard log.args.count == 1, !log.args[0].contains("-no-voice"), !m.viewOnly else { return bad("closed Skydive forced view only") }
      guard apps.opened.isEmpty, m.listening.presses == 0 else { return bad("idle listener opened an app") }
      m.stop()
      return true
    }
    // Not installed, or no Accessibility: still view only.
    for missingApp in [true, false] {
      run {
        let (m, _, _, log, apps) = harness()
        if missingApp { apps.installed = [] } else { m.accessOK = false }
        m.startTrustedListener()
        guard log.args.count == 1, log.args[0].contains("-no-voice") else { return bad("view only fallback kept") }
        m.stop()
        return true
      }
    }
    // Both closed, controls arriving late: open each once, press once.
    run {
      let (m, _, sky, _, apps) = harness()
      m.listening.startStep = .milliseconds(20)
      trusted(m)
      guard apps.opened.isEmpty else { return bad("opened before unmute") }
      m.event("voice 1")
      pump(1.4)
      guard apps.opened == [.chatGPT, .skydive], m.listening.presses == 0 else { return bad("cold open (\(apps.opened.count))") }
      guard apps.activated == [.skydive] else { return bad("missing window brings only Skydive forward") }
      sky.button = .start
      pump(0.4)
      guard m.listening.presses == 1 else { return bad("delayed control pressed once (\(m.listening.presses))") }
      m.stop()
      return true
    }
    // Hidden Skydive with ChatGPT running: only Skydive is brought back. A live mic is not toggled.
    run {
      let (m, _, sky, _, apps) = harness()
      apps.running = [.chatGPT, .skydive]
      apps.hidden = [.skydive]
      sky.button = .stop
      sky.capture = .capturing
      trusted(m)
      m.event("voice 1")
      pump(0.25)
      guard apps.opened == [.skydive], apps.activated.isEmpty, m.listening.presses == 0 else { return bad("hidden Skydive") }
      m.stop()
      return true
    }
    // Nested Skydive is found in whichever ChatGPT app carries it.
    run {
      let apps = [URL(fileURLWithPath: "/a/Codex.app"), URL(fileURLWithPath: "/b/ChatGPT.app")]
      let found = SkydiveApps.nested(in: apps, exists: { $0.hasPrefix("/b/") })
      guard found?.path == "/b/ChatGPT.app/Contents/Resources/Skydive.app",
        SkydiveApps.nested(in: apps, exists: { _ in false }) == nil
      else { return bad("nested lookup") }
      return true
    }
    // A private viewer, the same as the iPhone, even after an earlier view-only choice.
    run {
      let (m, _, sky, _, apps) = harness()
      m.viewOnly = true
      sky.button = .start
      m.event("session 192.0.2.5")
      m.event("voice 1")
      pump(0.3)
      guard apps.opened == [.chatGPT, .skydive], m.listening.presses == 1 else { return bad("private viewer") }
      m.stop()
      return true
    }
    // Muted, view only, or sync off: nothing opens and nothing is pressed.
    for mode in 0..<3 {
      run {
        let (m, _, sky, _, apps) = harness()
        sky.button = .start
        if mode == 2 { m.autoListen = false }
        trusted(m)
        if mode == 1 { m.viewOnly = true }
        if mode != 0 { m.event("voice 1") }
        pump(0.2)
        guard apps.opened.isEmpty else { return bad("opened while muted, view only or sync off (\(mode))") }
        // View only never receives voice from the helper, so only the others assert no press.
        if mode != 1 { guard m.listening.presses == 0 else { return bad("pressed (\(mode))") } }
        m.stop()
        return true
      }
    }
    // Mute while Skydive is still opening: no press, and the Mac mic comes back.
    run {
      let (m, mic, sky, _, apps) = harness()
      apps.hold = true
      trusted(m)
      m.event("voice 1")
      pump(0.2)
      guard apps.release != nil, mic.claimed else { return bad("launch not in flight") }
      m.event("voice 0")
      sky.button = .start
      apps.release?.resume()
      pump(0.3)
      guard m.listening.presses == 0, !mic.claimed else { return bad("mute during launch") }
      m.stop()
      return true
    }
    // A launch that fails says so and presses nothing.
    run {
      let (m, _, sky, _, apps) = harness()
      apps.fails = true
      sky.button = .start
      trusted(m)
      m.event("voice 1")
      pump(0.3)
      guard m.listening.presses == 0, m.notice.hasPrefix("Couldn’t open Skydive") else { return bad("launch failure") }
      m.stop()
      return true
    }
    // A Skydive with no window has no button: one menu start, never a second press of anything.
    func menuOnly(_ m: Model) {
      m.listening.menuReader = { AXUIElementCreateSystemWide() }
      m.listening.windowlessSupported = true  // Simulated, whatever the host runs.
    }
    run {
      let (m, _, sky, _, apps) = harness()
      menuOnly(m)
      var ready = 0
      m.listening.ready = { ready += 1 }
      trusted(m)
      m.event("voice 1")
      pump(0.3)
      guard apps.opened == [.chatGPT, .skydive], m.listening.menuPresses == 1, ready == 0 else { return bad("menu start") }
      m.event("voice 1")
      pump(0.3)
      guard apps.activated == [.skydive] else { return bad("repeated voice event took focus again") }
      sky.button = .start
      pump(0.2)
      guard m.listening.menuPresses == 1, m.listening.presses == 0, ready == 0 else { return bad("pressed again after menu start") }
      sky.button = .stop
      sky.capture = .capturing
      m.event("voice 1")
      pump(0.3)
      guard ready == 1, m.listening.menuPresses == 1, m.listening.presses == 0 else { return bad("menu start confirmation") }
      m.stop()
      return true
    }
    // Skydive stays windowless: sustained capture alone confirms, and again after a quick re-unmute.
    for capture in [Capture.capturing, .idle, .unknown] {
      run {
        let (m, _, sky, _, _) = harness()
        menuOnly(m)
        m.listening.startStep = .milliseconds(20)
        var ready = 0
        m.listening.ready = { ready += 1 }
        sky.capture = .idle
        trusted(m)
        m.event("voice 1")
        pump(0.5)
        sky.capture = capture
        pump(0.3)
        let expected = capture == .capturing ? 1 : 0
        guard ready == expected, m.listening.menuPresses == 1, m.listening.presses == 0 else { return bad("windowless start") }
        if capture == .capturing {
          m.event("voice 0")
          pump(0.05)
          m.event("voice 1")
          pump(0.5)
          guard ready == 2, m.listening.menuPresses == 1, m.listening.presses == 0 else { return bad("windowless re-unmute") }
        }
        m.stop()
        return true
      }
    }
    // The input changes after a menu start: the start is cancelled once.
    run {
      let (m, mic, sky, _, _) = harness()
      menuOnly(m)
      m.listening.startStep = .milliseconds(20)
      var ready = 0
      m.listening.ready = { ready += 1 }
      trusted(m)
      m.event("voice 1")
      pump(0.5)
      guard m.listening.menuPresses == 1 else { return bad("menu start before route change") }
      mic.cableCurrent = false
      sky.button = .pending
      pump(0.2)
      guard m.listening.presses == 1, ready == 0 else { return bad("route change after menu start") }
      m.stop()
      return true
    }
    // Mute after a menu start that never captured: the Mac mic waits for a long quiet stretch.
    run {
      let (m, mic, sky, _, _) = harness()
      menuOnly(m)
      sky.capture = .idle
      var tick = 0.0
      var lastHeld = 0.0
      m.listening.clock = {
        tick += 0.125
        if mic.claimed { lastHeld = tick }
        return tick
      }
      trusted(m)
      m.event("voice 1")
      pump(0.3)
      let muted = tick
      m.event("voice 0")
      pump(2)
      guard !mic.claimed, lastHeld - muted >= 7.5, m.listening.menuPresses == 1 else { return bad("mute after menu start") }
      m.stop()
      return true
    }
    // A button that is there is used instead of the menu, and a manual mute is left alone.
    for first in [Listening.Action.start, .stop] {
      run {
        let (m, _, sky, _, _) = harness()
        menuOnly(m)
        sky.button = first
        trusted(m)
        m.event("voice 1")
        pump(0.2)
        sky.button = nil
        pump(0.2)
        guard m.listening.menuPresses == 0, m.listening.presses == (first == .start ? 1 : 0) else { return bad("menu used beside a button") }
        m.stop()
        return true
      }
    }
    // A browser session opens no app and uses no menu.
    run {
      let (m, _, _, _, apps) = harness()
      menuOnly(m)
      apps.running = [.skydive]
      trusted(m)
      m.browser = true
      m.event("voice 1")
      pump(0.3)
      guard apps.opened.isEmpty, m.listening.menuPresses == 0 else { return bad("browser used the menu") }
      m.browser = false
      m.stop()
      return true
    }
    // Mute or disconnect while Skydive is opening: no menu start.
    for disconnect in [false, true] {
      run {
        let (m, _, _, _, apps) = harness()
        menuOnly(m)
        apps.hold = true
        trusted(m)
        m.event("voice 1")
        pump(0.2)
        guard apps.release != nil else { return bad("launch not in flight") }
        if disconnect { m.clearSession() } else { m.event("voice 0") }
        apps.release?.resume()
        pump(0.3)
        guard m.listening.menuPresses == 0, m.listening.presses == 0 else { return bad("menu after cancel (\(disconnect))") }
        m.stop()
        return true
      }
    }
    // Show Composer reveals the button: it is used and no menu voice is started.
    run {
      let (m, _, _, _, _) = harness()
      menuOnly(m)
      m.listening.startStep = .milliseconds(20)
      m.listening.composerReader = { AXUIElementCreateSystemWide() }
      m.listening.buttonReader = { [weak m] in
        m?.listening.composerPresses == 1 ? (.start, AXUIElementCreateSystemWide()) : nil
      }
      trusted(m)
      m.event("voice 1")
      pump(0.6)
      guard m.listening.composerPresses == 1, m.listening.presses == 1, m.listening.menuPresses == 0 else {
        return bad("show composer")
      }
      m.stop()
      return true
    }
    /// A windowless Skydive whose Stop Voice item is enabled while `menu.stop` is true.
    final class Menu {
      var stop = false
      /// Reads that fail although the item is there, like a slow AX call.
      var blips = 0
      /// The item goes away once pressed, until someone else starts a voice.
      var endsOnPress = false
    }
    func owned(_ timeout: Duration? = nil) -> (Model, FakeMic, FakeSkydive, Menu) {
      let (m, mic, sky, _, _) = harness()
      let menu = Menu()
      menuOnly(m)
      m.listening.menuStopReader = { [weak m] in
        if menu.blips > 0 {
          menu.blips -= 1
          return nil
        }
        if menu.endsOnPress && m?.listening.menuStopPresses != 0 { return nil }
        return menu.stop ? AXUIElementCreateSystemWide() : nil
      }
      m.listening.startStep = .milliseconds(20)
      if let timeout { m.listening.startLimit = timeout }
      sky.capture = .idle
      trusted(m)
      m.event("voice 1")
      return (m, mic, sky, menu)
    }
    // Immediate mute, Stop Voice enabled late: one stop, and the cable is held until it is gone.
    run {
      let (m, mic, _, menu) = owned()
      pump(0.5)
      m.event("voice 0")
      pump(0.05)
      menu.stop = true
      pump(0.6)
      // Idle audio for far longer than the quiet stretch must not confirm while it is enabled.
      guard m.listening.menuStopPresses == 1, mic.claimed else { return bad("delayed menu stop") }
      menu.stop = false
      pump(1.5)
      guard m.listening.menuStopPresses == 1, !mic.claimed else { return bad("menu stop confirmed") }
      m.stop()
      return true
    }
    // Unmuting again while that stop is in flight: wait for it, then exactly one new start.
    run {
      let (m, _, _, menu) = owned()
      pump(0.5)
      menu.stop = true
      m.event("voice 0")
      pump(0.05)
      m.event("voice 1")
      pump(0.3)
      guard m.listening.menuStopPresses == 1, m.listening.menuPresses == 1 else { return bad("start during a menu stop") }
      menu.blips = 1
      pump(0.2)
      guard menu.blips == 0, m.listening.menuPresses == 1 else { return bad("one missed read ended the menu stop") }
      menu.stop = false
      pump(0.6)
      guard m.listening.menuStopPresses == 1, m.listening.menuPresses == 2 else { return bad("restart after menu stop") }
      m.stop()
      return true
    }
    // A lost route and a timed out start each stop the menu voice, with no restart.
    for routeLost in [true, false] {
      run {
        let (m, mic, _, menu) = owned(routeLost ? nil : .milliseconds(800))
        pump(0.5)
        guard m.listening.menuPresses == 1 else { return bad("menu start (\(routeLost))") }
        if routeLost { mic.cableCurrent = false }
        menu.endsOnPress = true
        menu.stop = true
        pump(1)
        m.event("voice 1")
        pump(0.2)
        guard m.listening.menuStopPresses == 1, m.listening.menuPresses == 1 else { return bad("abandoned menu voice (\(routeLost))") }
        // The person's own voice after ours ended is left alone.
        menu.endsOnPress = false
        m.event("voice 0")
        pump(0.5)
        guard m.listening.menuStopPresses == 1 else { return bad("stopped a later voice (\(routeLost))") }
        menu.stop = false
        m.stop()
        return true
      }
    }
    // A confirmed menu voice: the person picks another input, then mutes the phone. That voice is
    // theirs now. With the cable still held, the same mute stops it once.
    for inputChanged in [true, false] {
      run {
        let (m, mic, sky, menu) = owned()
        var ready = 0
        m.listening.ready = { ready += 1 }
        pump(0.5)
        menu.stop = true
        sky.capture = .capturing
        pump(0.5)
        guard ready == 1, m.listening.menuPresses == 1 else { return bad("confirmed menu voice (\(inputChanged))") }
        if inputChanged { mic.cableCurrent = false }
        m.event("voice 0")
        pump(0.5)
        guard m.listening.menuStopPresses == (inputChanged ? 0 : 1), m.listening.presses == 0 else {
          return bad("mute after confirmed menu voice (\(inputChanged))")
        }
        if inputChanged {
          // Ownership is gone, not just skipped once: a later turn on the cable leaves it alone.
          m.event("voice 1")
          pump(0.5)
          m.event("voice 0")
          pump(0.5)
          guard m.listening.menuStopPresses == 0 else { return bad("revoked menu voice stopped later") }
        }
        menu.stop = false
        m.stop()
        return true
      }
    }
    // A repeated voice event after the input changed finds no cable: the confirmed voice stays.
    run {
      let (m, mic, sky, menu) = owned()
      var ready = 0
      m.listening.ready = { ready += 1 }
      pump(0.5)
      menu.stop = true
      sky.capture = .capturing
      pump(0.5)
      guard ready == 1 else { return bad("confirmed before repeated event") }
      mic.cableCurrent = false
      m.automatic = false
      m.event("voice 1")
      pump(0.8)
      guard !mic.cableCurrent, m.listening.menuStopPresses == 0, m.listening.menuPresses == 1 else {
        return bad("repeated event stopped a local voice")
      }
      menu.stop = false
      m.stop()
      m.automatic = true
      return true
    }
    // macOS 14.0 and 14.1 cannot verify a windowless start: none is made, and the notice says what to do.
    // A button that shows up late is pressed as usual.
    for lateButton in [false, true] {
      run {
        let (m, _, sky, _, _) = harness()
        menuOnly(m)
        m.listening.windowlessSupported = false
        m.listening.startStep = .milliseconds(20)
        m.listening.startLimit = .milliseconds(800)
        sky.capture = .unknown
        trusted(m)
        m.event("voice 1")
        pump(0.4)
        if lateButton { sky.button = .start }
        pump(1)
        guard m.listening.menuPresses == 0, m.listening.presses == (lateButton ? 1 : 0),
          m.notice.contains("macOS 14.2") == !lateButton
        else { return bad("unsupported windowless start (\(lateButton))") }
        m.stop()
        return true
      }
    }
    // A menu voice someone else started (only Stop Voice enabled) is never stopped.
    run {
      let (m, _, sky, _, _) = harness()
      m.listening.menuStopReader = { AXUIElementCreateSystemWide() }
      m.listening.startStep = .milliseconds(20)
      sky.capture = .idle
      trusted(m)
      m.event("voice 1")
      pump(0.5)
      m.event("voice 0")
      pump(0.5)
      guard m.listening.menuStopPresses == 0, m.listening.menuPresses == 0 else { return bad("stopped another voice") }
      m.stop()
      return true
    }
    // Fixed words only: no paths or addresses.
    run {
      guard lines.contains("mic startup menu requested"), lines.contains("mic opening chatgpt"), lines.contains("mic opening skydive"),
        lines.contains("mic skydive open failed"),
        !lines.contains(where: { $0.contains("nonexistent") || $0.contains("192.0.2.5") })
      else { return bad("traces") }
      return true
    }
    return passed
  }
}
