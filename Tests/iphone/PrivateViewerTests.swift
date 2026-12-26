// SPDX-License-Identifier: GPL-3.0-only
import Foundation

// Run scripts/test_private_viewer.sh to test the viewer protocol without opening a Mac session.
@main struct PrivateViewerTests {
  static func main() {
    displayRequests()
    frameRevisions()
    touchGrant()
    trackpad()
    var mic = SessionMicStart()
    precondition(!mic.take())
    mic.arm(true)
    // A retry before a frame must not consume the request.
    precondition(mic.take())
    precondition(!mic.take())
    mic.arm(true)
    mic.cancel()
    precondition(!mic.take())
    mic.arm(false)
    precondition(!mic.take())
    microphonePermission()
    visibleCrop()
    lensSize()
    aimingAids()
    print("Private viewer protocol and crop checks passed")
  }

  private static func aimingAids() {
    let image = CGRect(x: 0, y: 0, width: 400, height: 200)
    func spot(_ x: CGFloat, _ y: CGFloat, touches: Int = 1, controlled: Bool = false) -> CGPoint? {
      AimRing.spot(CGPoint(x: x, y: y), image: image, touches: touches, controlled: controlled)
    }
    // Placed exactly under the finger, including at the image edges.
    precondition(spot(123.5, 45) == CGPoint(x: 123.5, y: 45))
    precondition(spot(0, 0) == .zero)
    precondition(spot(400, 200) == CGPoint(x: 400, y: 200))
    // Hidden in the letterbox, for two fingers, with no finger, under control and with no image.
    precondition(spot(10, -1) == nil)
    precondition(spot(401, 10) == nil)
    precondition(spot(10, 10, touches: 2) == nil)
    precondition(spot(10, 10, touches: 0) == nil)
    precondition(spot(10, 10, controlled: true) == nil)
    precondition(AimRing.spot(.zero, image: .zero, touches: 1, controlled: false) == nil)
    // Visible around a fingertip and long enough to see after a tap.
    precondition(AimRing.diameter >= 80)
    precondition(AimRing.linger >= 0.3 && AimRing.fade > 0)

    let tip = CGPoint(x: 220, y: 115)
    let frame = PointerArrow.frame(tip: tip)
    precondition(frame.origin == tip && frame.size == PointerArrow.size)
    precondition(PointerArrow.points.first == .zero)
    precondition(PointerArrow.points.allSatisfy {
      $0.x >= 0 && $0.y >= 0 && $0.x <= PointerArrow.size.width && $0.y <= PointerArrow.size.height
    })
    precondition(PointerArrow.size.height >= 32 && PointerArrow.outline >= 2)
    arrowMirroring()
  }

  private static func arrowMirroring() {
    let reach = CGSize(width: PointerArrow.size.width + PointerArrow.outline,
      height: PointerArrow.size.height + PointerArrow.outline)
    // Unscrolled, scrolled, and letterboxed (negative offset) viewports.
    for origin in [CGPoint.zero, CGPoint(x: 500, y: 300), CGPoint(x: -40, y: -120)] {
      let view = CGRect(origin: origin, size: CGSize(width: 320, height: 200))
      let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (view.minX, view.minY, 1, 1), (view.maxX, view.minY, -1, 1),
        (view.minX, view.maxY, 1, -1), (view.maxX, view.maxY, -1, -1),
      ]
      for (x, y, mirrorX, mirrorY) in corners {
        let tip = CGPoint(x: x, y: y)
        let mirror = PointerArrow.mirror(tip: tip, in: view)
        precondition(mirror == CGPoint(x: mirrorX, y: mirrorY))
        // The tip stays put, and the rest of the arrow points back into the viewport.
        for point in PointerArrow.points {
          let drawn = CGPoint(x: tip.x + point.x * mirror.x, y: tip.y + point.y * mirror.y)
          precondition(drawn.x >= view.minX && drawn.x <= view.maxX)
          precondition(drawn.y >= view.minY && drawn.y <= view.maxY)
        }
      }
      precondition(PointerArrow.mirror(tip: CGPoint(x: view.midX, y: view.midY), in: view) ==
        CGPoint(x: 1, y: 1))
      // Mirrors only once the outlined arrow no longer fits.
      let fit = CGPoint(x: view.maxX - reach.width, y: view.maxY - reach.height)
      precondition(PointerArrow.mirror(tip: fit, in: view) == CGPoint(x: 1, y: 1))
      precondition(PointerArrow.mirror(tip: CGPoint(x: fit.x + 0.5, y: fit.y + 0.5), in: view) ==
        CGPoint(x: -1, y: -1))
    }
  }

  private static func trackpad() {
    let image = CGRect(x: 0, y: 0, width: 400, height: 200)
    let crop = CGRect(x: 200, y: 50, width: 100, height: 100)
    let start = TrackpadPosition.moved(nil, by: .zero, viewport: crop, image: image)
    precondition(start == CGPoint(x: 250, y: 100))
    let moved = TrackpadPosition.moved(start, by: CGPoint(x: -30, y: 15), viewport: crop, image: image)
    precondition(moved == CGPoint(x: 220, y: 115))
    let smaller = CGRect(x: 0, y: 0, width: 320, height: 160)
    let scaled = TrackpadPosition.resized(moved, from: image, to: smaller)
    precondition(scaled == CGPoint(x: 176, y: 92))
    precondition(TrackpadPosition.resized(scaled, from: smaller, to: image) == moved)
    precondition(TrackpadPosition.resized(start, from: .zero, to: image) == nil)
    let original = TouchPoint(moved!, within: image)!
    let afterResize = TouchPoint(scaled!, within: smaller)!
    precondition(TouchAction.tap(original).command(display: 1) == "tap 1 5500 5750")
    precondition(TouchAction.tap(afterResize).command(display: 1) == "tap 1 5500 5750")
    let origin = TouchPoint(start!, within: image)!
    precondition(TouchAction.drag(origin, afterResize).command(display: 1) == "drag 1 6250 5000 5500 5750")
    precondition(TouchAction.scroll(afterResize, -3).command(display: 1) == "scroll 1 5500 5750 -3")
    precondition(TouchAction.move(afterResize).command(display: 1) == "move 1 5500 5750")

    var pacer = PointerPacer()
    precondition(pacer.wait(now: 10) == nil && pacer.take(now: 10) == nil)
    pacer.offer("move a", isMove: true, now: 10)
    precondition(pacer.take(now: 10.01) == nil, "A new move waits so a second finger can cancel it")
    pacer.offer("move b", isMove: true, now: 10.04)
    precondition(pacer.take(now: 10.051) == "move b", "Moves coalesce to the final spot without postponing")
    precondition(pacer.wait(now: 10.06) == nil)
    pacer.offer("move next", isMove: true, now: 10.06)
    precondition(pacer.take(now: 10.102) == "move next", "Continuous movement keeps the beat")
    pacer.offer("move c", isMove: true, now: 10.11)
    pacer.offer("tap", isMove: false, now: 10.12)
    precondition(pacer.take(now: 10.12) == nil, "A tap waits out the gap after a move")
    precondition(pacer.take(now: 10.153) == "tap")
    precondition(pacer.wait(now: 10.2) == nil, "A tap discards the older waiting move")
    pacer.offer("scroll", isMove: false, now: 11)
    precondition(pacer.take(now: 11) == "scroll", "An idle action goes out at once")
    pacer.offer("move d", isMove: true, now: 11.01)
    pacer.cancelMove()
    precondition(pacer.wait(now: 12) == nil)
    pacer.offer("tap", isMove: false, now: 12)
    pacer.clear()
    precondition(pacer.take(now: 12) == nil)
    let edge = TrackpadPosition.moved(moved, by: CGPoint(x: 900, y: -900), viewport: crop, image: image)!
    precondition(crop.contains(edge) && edge.y == 50 && edge.x > 299)
    precondition(TrackpadPosition.moved(edge, by: .zero, viewport: .zero, image: image) == nil)
    let letterbox = CGRect(x: 0, y: -200, width: 400, height: 600)
    precondition(TrackpadPosition.moved(nil, by: .zero, viewport: letterbox, image: image) ==
      CGPoint(x: 200, y: 100))
  }

  private static func displayRequests() {
    var requests = PrivateDisplayRequests()
    precondition(!requests.request(.second))
    precondition(!requests.accept("PH1:virtual:on"))
    precondition(requests.accept("PH1:ready"))
    precondition(requests.request(.second))
    precondition(!requests.request(.virtual))
    precondition(requests.accept("PH1:virtual:off"))
    precondition(requests.targetRevision == 0)
    precondition(requests.pending == .second)
    precondition(!requests.accept("PH1:second:garbage"))
    precondition(requests.pending == .second)
    precondition(requests.accept("PH1:second:on"))
    precondition(requests.pending == nil)
    precondition(requests.notice == "Second display approved")
    precondition(requests.targetRevision == 1)
    precondition(requests.request(.virtual))
    precondition(requests.accept("PH1:virtual:off"))
    precondition(requests.pending == nil)
    precondition(requests.notice == "Virtual display unavailable or declined")
    precondition(requests.targetRevision == 1)
    precondition(requests.request(.virtual))
    precondition(requests.accept("PH1:second:off"))
    precondition(requests.targetRevision == 2)
    precondition(requests.pending == .virtual)
    precondition(requests.accept("PH1:virtual:on"))
    precondition(requests.targetRevision == 3)
    precondition(requests.accept("PH1:second:off"))
    precondition(requests.targetRevision == 3)
    precondition(requests.request(.virtual))
    precondition(requests.accept("PH1:virtual:off")) // Rate-limited repeat.
    precondition(requests.targetRevision == 4)
    precondition(requests.pending == nil)
    precondition(requests.accept("PH1:virtual:off")) // Subsequent revocation.
    precondition(requests.targetRevision == 5)
    requests = PrivateDisplayRequests()
    precondition(!requests.request(.virtual))
    precondition(PrivateDisplay.both.request == "pair")
    precondition(PrivateDisplay.second.request == "second")
    precondition(PrivateDisplay.second.received(available: 1) == .main)
    precondition(PrivateDisplay.both.received(available: 1) == .main)
    precondition(PrivateDisplay.second.received(available: 2) == .second)
  }

  private static func frameRevisions() {
    var gate = PrivateFrameGate()
    let initialMain = gate.request(for: .main)
    precondition(gate.accepts(initialMain))
    precondition(!gate.losesSecond(initialMain))

    gate.invalidate() // Select Second while Main is in flight.
    let second = gate.request(for: .second)
    precondition(!gate.accepts(initialMain))
    precondition(gate.accepts(second))
    precondition(gate.losesSecond(second))

    gate.invalidate() // Return to Main before the original response comes back.
    let main = gate.request(for: .main)
    precondition(!gate.accepts(initialMain))
    precondition(!gate.accepts(second))
    precondition(!gate.losesSecond(second))

    var requests = PrivateDisplayRequests()
    precondition(requests.accept("PH1:ready"))
    let beforeApproval = requests.targetRevision
    precondition(requests.accept("PH1:second:on"))
    precondition(!requests.targetChanged(for: .main, since: beforeApproval))
    precondition(requests.targetChanged(for: .second, since: beforeApproval))
    precondition(requests.targetChanged(for: .both, since: beforeApproval))
    precondition(gate.accepts(main))

    gate.invalidate() // Select Both.
    let both = gate.request(for: .both)
    let beforeRevocation = requests.targetRevision
    precondition(requests.accept("PH1:second:off"))
    if requests.targetChanged(for: both.display, since: beforeRevocation) {
      gate.invalidate()
    }
    precondition(!gate.accepts(both))
    precondition(!gate.losesSecond(both))
    let freshBoth = gate.request(for: .both)
    precondition(gate.accepts(freshBoth))
    precondition(gate.losesSecond(freshBoth))

    gate.invalidate() // Connection ends.
    precondition(!gate.accepts(freshBoth))
    precondition(gate.accepts(gate.request(for: .main)))
  }

  private static func touchGrant() {
    var grant = PrivateTouchGrant()
    precondition(!grant.request(display: .main, ready: false))
    precondition(!grant.request(display: .both, ready: true))
    precondition(grant.receive("PH1:control:on", ready: false, visible: .main) == .ignored)
    precondition(grant.index(for: .main) == nil)
    precondition(grant.request(display: .second, ready: true))
    precondition(grant.index(for: .second) == nil)
    precondition(grant.receive("PH1:control:on", ready: true, visible: .second) == .ignored)
    precondition(grant.mode == .granted)
    precondition(grant.index(for: .second) == 1)
    precondition(grant.index(for: .both) == nil)
    precondition(grant.index(for: nil) == nil)

    let fallback = PrivateDisplay.second.received(available: 1)
    precondition(grant.index(for: fallback) == nil)
    precondition(grant.stop())
    precondition(grant.index(for: .second) == nil)
    precondition(!grant.request(display: fallback, ready: true))
    precondition(grant.receive("PH1:control:on", ready: true, visible: fallback) == .ignored)
    precondition(grant.index(for: fallback) == nil)
    precondition(grant.receive("PH1:control:off", ready: true, visible: fallback) == .ignored)

    precondition(grant.request(display: .main, ready: true))
    precondition(grant.receive("PH1:control:on", ready: true, visible: .second) == .release)
    precondition(grant.index(for: .second) == nil)
    precondition(!grant.request(display: .main, ready: true))
    precondition(grant.receive("PH1:control:off", ready: true, visible: .main) == .ignored)

    precondition(grant.request(display: .main, ready: true))
    precondition(grant.stop())
    precondition(grant.receive("PH1:control:on", ready: true, visible: .main) == .ignored)
    precondition(grant.mode == .viewOnly)
    precondition(!grant.request(display: .main, ready: true))
    precondition(grant.receive("PH1:control:off", ready: true, visible: .main) == .ignored)

    precondition(grant.request(display: .main, ready: true))
    precondition(grant.receive("PH1:control:off", ready: true, visible: .main) == .denied)
    precondition(grant.request(display: .main, ready: true))
    precondition(grant.receive("PH1:control:on", ready: true, visible: .main) == .ignored)
    precondition(grant.index(for: .main) == 0)
    precondition(grant.receive("PH1:control:off", ready: true, visible: .main) == .ignored)
    precondition(grant.index(for: .main) == nil)

    grant = PrivateTouchGrant()
    precondition(grant.receive("PH1:control:on", ready: true, visible: .main) == .release)
    precondition(grant.index(for: .main) == nil)
  }

  private static func microphonePermission() {
    var permission = PrivateMicPermission()
    precondition(permission.request(bluetoothOnly: true) == nil)
    permission.move(to: .active)
    let first = permission.request(bluetoothOnly: true)!
    precondition(permission.request(bluetoothOnly: false) == nil)
    permission.move(to: .inactive)
    precondition(permission.resolve(first, allowed: true) == .granted)
    precondition(permission.takeApprovedInput() == nil)
    permission.move(to: .active)
    precondition(permission.takeApprovedInput() == true)
    precondition(permission.takeApprovedInput() == nil)

    let denied = permission.request(bluetoothOnly: false)!
    permission.move(to: .inactive)
    precondition(permission.resolve(denied, allowed: false) == .denied)
    permission.move(to: .active)
    precondition(permission.takeApprovedInput() == nil)

    let abandoned = permission.request(bluetoothOnly: false)!
    permission.move(to: .inactive)
    permission.move(to: .background)
    permission.move(to: .active)
    let fresh = permission.request(bluetoothOnly: true)!
    precondition(permission.resolve(abandoned, allowed: true) == .ignored)
    precondition(permission.takeApprovedInput() == nil)
    precondition(permission.resolve(fresh, allowed: true) == .granted)
    precondition(permission.takeApprovedInput() == true)

    let alreadyApproved = permission.request(bluetoothOnly: false)!
    permission.move(to: .inactive)
    precondition(permission.resolve(alreadyApproved, allowed: true) == .granted)
    permission.move(to: .background)
    permission.move(to: .active)
    precondition(permission.takeApprovedInput() == nil)

    let canceled = permission.request(bluetoothOnly: false)!
    permission.cancel()
    precondition(permission.resolve(canceled, allowed: true) == .ignored)
  }

  private static func visibleCrop() {
    let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
    let pixels = CGSize(width: 1600, height: 800)
    precondition(PrivateCrop.pixels(
      visible: CGRect(x: -20, y: -100, width: 440, height: 400),
      imageBounds: bounds, imagePixels: pixels) == CGRect(x: 0, y: 0, width: 1600, height: 800))
    precondition(PrivateCrop.pixels(
      visible: CGRect(x: 100, y: 25, width: 150, height: 100),
      imageBounds: bounds, imagePixels: pixels) == CGRect(x: 400, y: 100, width: 600, height: 400))
    precondition(PrivateCrop.pixels(
      visible: CGRect(x: -10, y: 50, width: 50, height: 200),
      imageBounds: bounds, imagePixels: pixels) == CGRect(x: 0, y: 200, width: 160, height: 600))
    precondition(PrivateCrop.pixels(
      visible: CGRect(x: 400, y: 0, width: 100, height: 100),
      imageBounds: bounds, imagePixels: pixels) == nil)
    precondition(PrivateCrop.pixels(visible: bounds, imageBounds: .zero, imagePixels: pixels) == nil)
  }

  private static func lensSize() {
    precondition(PrivateCrop.lensSize(for: CGSize(width: 1600, height: 800)) == CGSize(width: 600, height: 300))
    precondition(PrivateCrop.lensSize(for: CGSize(width: 400, height: 1600)) == CGSize(width: 150, height: 600))
    precondition(PrivateCrop.lensSize(for: CGSize(width: 400, height: 200)) == CGSize(width: 400, height: 200))
    precondition(PrivateCrop.lensSize(for: CGSize(width: 12_000, height: 1)) == CGSize(width: 600, height: 1))
  }
}
