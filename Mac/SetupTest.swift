// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

@MainActor extension Model {
  // Exercise the QR gate without asking macOS for a permission or making a room.
  func testSetup() -> Bool {
    guard testMode, child == nil, testStopListening(), testRemotePair() else { return false }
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
