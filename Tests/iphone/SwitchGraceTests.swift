// SPDX-License-Identifier: GPL-3.0-only
// An approved session survives a short switch to another app (MenuSwitchGrace).
import Foundation

extension TrustTests {
  private final class Rig {
    var clock = 0.0
    var begun = 0
    var ended: [Int] = []
    var flushed: [Bool] = []
    var expiries: [() -> Void] = []
    var timers: [() -> Void] = []
    var cancelled = 0
    var timeouts = 0
    var refuse = false
    var expireAtBegin = false
    lazy var grace: MenuSwitchGrace = MenuSwitchGrace(
      begin: { [unowned self] onExpiry in
        if refuse { return nil }
        begun += 1
        expiries.append(onExpiry)
        if expireAtBegin { onExpiry() }
        return begun
      },
      end: { [unowned self] token, flush in
        ended.append(token)
        flushed.append(flush)
      },
      schedule: { [unowned self] _, fire in
        timers.append(fire)
        return { [unowned self] in cancelled += 1 }
      },
      now: { [unowned self] in clock })
    func leave() -> Bool { grace.leave(onTimeout: { [unowned self] in timeouts += 1 }) }
  }

  static func switchGrace() {
    check("switch: the hold and its flush stay within 17 s",
      MenuSwitchGrace.holdSeconds + MenuSwitchGrace.flushSeconds <= 17)

    for i in 0..<16 {
      let all = i == 0b1011  // active, not closed, approved, resumable
      let got = MenuSwitchGrace.eligible(
        active: i & 1 != 0, closed: i & 4 != 0, approved: i & 2 != 0, resumable: i & 8 != 0)
      check("switch eligible \(i)", got == all)
    }

    let scenes: [MenuScene] = [.active, .inactive, .background]
    for from in scenes {
      for to in scenes {
        check("switch control \(from)->\(to): a pending or view-only session releases nothing",
          !MenuSwitchGrace.releasesControl(from: from, to: to, granted: false))
        check("switch control \(from)->\(to): only leaving the foreground releases a grant",
          MenuSwitchGrace.releasesControl(from: from, to: to, granted: true) == (from == .active && to != .active))
      }
    }

    do {
      let r = Rig()
      check("switch: leaving holds one task", r.leave() && r.grace.isHolding && r.begun == 1)
      r.clock = 5
      check("switch: leaving again reuses it", r.leave() && r.begun == 1 && r.timers.count == 1)
      r.clock = 10
      check("switch: back in time keeps the connection", r.grace.comeBack())
      check("switch: back ends the task once", r.ended == [1] && !r.grace.isHolding && r.cancelled == 1)
      r.timers[0]()
      r.expiries[0]()
      check("switch: stale timer and expiry do nothing", r.timeouts == 0 && r.ended == [1])
      check("switch: a new departure starts a new task", r.leave() && r.begun == 2)
      r.timers[0]()
      r.expiries[0]()
      check("switch: old callbacks cannot end the new hold", r.grace.isHolding && r.timeouts == 0)
    }

    for useTimer in [true, false] {
      let r = Rig()
      _ = r.leave()
      if useTimer { r.timers[0]() } else { r.expiries[0]() }
      r.timers[0]()
      r.expiries[0]()
      check("switch timeout \(useTimer): suspends and ends once", r.timeouts == 1 && r.ended == [1])
      check("switch timeout \(useTimer): only the timer delays the end", r.flushed == [useTimer])
      check("switch timeout \(useTimer): nothing left to hold", !r.grace.isHolding && r.grace.comeBack())
    }

    do {
      let r = Rig()
      _ = r.leave()
      r.clock = 60
      check("switch: an overdue return asks for a suspend", !r.grace.comeBack() && r.ended == [1])
    }

    do {
      let r = Rig()
      _ = r.leave()
      r.grace.cancel()
      r.grace.cancel()
      r.timers[0]()
      check("switch: pause, end or disconnect releases once, no callback", r.ended == [1] && r.timeouts == 0)
    }

    do {
      let r = Rig()
      r.refuse = true
      check("switch: a refused task holds nothing", !r.leave() && !r.grace.isHolding && r.timers.isEmpty)
    }

    do {
      let r = Rig()
      r.expireAtBegin = true
      check("switch: expiry during begin holds nothing", !r.leave() && !r.grace.isHolding)
      check("switch: expiry during begin ends once", r.ended == [1] && r.timeouts == 0 && r.timers.isEmpty)
    }
  }
}
