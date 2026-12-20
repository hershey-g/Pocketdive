// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

@MainActor extension Model {
  // Exercise the QR gate without asking macOS for a permission or making a room.
  func testSetup() -> Bool {
    guard testMode, child == nil, testStopListening(), testRemotePair(), testTrust() else { return false }
    let sample = Model()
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
    let site = pocketdiveSite.absoluteString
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
    final class MemoryTrustStore: TrustStore {
      var value: String?
      var saves = 0
      func load() -> String? { value }
      func save(_ trust: String) { value = trust; saves += 1 }
      func clear() { value = nil }
    }
    let first = String(repeating: "A", count: 43)
    let second = String(repeating: "B", count: 43)
    let old = String(repeating: "C", count: 43)
    let site = pocketdiveSite.absoluteString
    let sample = Model()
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
    _ = fakeSession(listening: false)
    sample.event("session trusted")
    guard !sample.connected, sample.child == nil, sample.input == nil, !sample.trustedListening else { return false }
    _ = fakeSession(listening: false)
    sample.pocket = true
    sample.event("session trusted")
    guard !sample.connected, sample.child == nil, !sample.pocket else { return false }
    // A code pairing session must not appear while only listening.
    _ = fakeSession(listening: true)
    sample.event("session pocket")
    guard !sample.connected, sample.child == nil, !sample.trustedListening, store.value == old else { return false }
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
    // 3. Digits typed and approved, then session pocket: candidate replaces the old T.
    startPairing(candidate: first)
    sample.event("verify phone")
    sample.phoneDigits = "123456"
    guard sample.canApprove else { return false }
    sample.approvePhone()
    guard store.value == old else { return false }
    sample.event("session pocket")
    guard sample.connected, store.value == first, store.saves == 1, sample.candidateTrust == nil,
      sample.hasTrustedIPhone
    else { return false }
    sample.stop()
    guard store.value == first else { return false }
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
    return true
  }
}
