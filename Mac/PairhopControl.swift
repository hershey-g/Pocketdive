// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import ApplicationServices

enum PairhopPermission: String, Equatable {
  case control, second, virtual

  var title: String {
    switch self {
    case .control: "Allow remote pointer control?"
    case .second: "Share a second display?"
    case .virtual: "Create a virtual display?"
    }
  }

  var detail: String {
    switch self {
    case .control: "This viewer can move the pointer, click, drag and scroll on its shared display until you stop control or the session ends."
    case .second: "This shares the first extended display with the current viewer."
    case .virtual: "This adds a display and shares it with the current viewer. It closes when the session ends."
    }
  }
}

struct PairhopPointer: Equatable {
  let display: CGDirectDisplayID
  let action: Action

  enum Action: Equatable {
    case move(Int, Int)
    case tap(Int, Int)
    case drag(Int, Int, Int, Int)
    case scroll(Int, Int, Int)
  }

  static func parse(_ words: ArraySlice<Substring>) -> PairhopPointer? {
    let fields = Array(words)
    guard fields.count >= 4, let display = UInt32(fields[1]), display != 0,
      String(display) == fields[1] else { return nil }
    func coordinate(_ index: Int) -> Int? {
      guard fields.indices.contains(index), let n = Int(fields[index]), (0...10_000).contains(n),
        String(n) == fields[index] else { return nil }
      return n
    }
    guard let x = coordinate(2), let y = coordinate(3) else { return nil }
    let action: Action
    switch (fields[0], fields.count) {
    case ("move", 4):
      action = .move(x, y)
    case ("tap", 4):
      action = .tap(x, y)
    case ("drag", 6):
      guard let x2 = coordinate(4), let y2 = coordinate(5) else { return nil }
      action = .drag(x, y, x2, y2)
    case ("scroll", 5):
      guard let delta = Int(fields[4]), (-10...10).contains(delta), delta != 0,
        String(delta) == fields[4] else { return nil }
      action = .scroll(x, y, delta)
    default:
      return nil
    }
    return .init(display: display, action: action)
  }

  static func point(_ x: Int, _ y: Int, in bounds: CGRect) -> CGPoint {
    CGPoint(x: bounds.minX + max(0, bounds.width - 1) * CGFloat(x) / 10_000,
            y: bounds.minY + max(0, bounds.height - 1) * CGFloat(y) / 10_000)
  }

  private static let sourceMarker: Int64 = 0x5061_6972_686f_70

  @MainActor static var localConsentEvent: Bool {
    guard let event = NSApp.currentEvent?.cgEvent else { return true }
    return event.getIntegerValueField(.eventSourceUserData) != sourceMarker &&
      event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid())
  }

  // Called only after the model validates the current helper, grant and display.
  func post() {
    guard CGDisplayIsActive(display) != 0, AXIsProcessTrusted(),
      let source = CGEventSource(stateID: .combinedSessionState) else { return }
    let bounds = CGDisplayBounds(display)
    guard !bounds.isEmpty, !bounds.isInfinite else { return }
    func mouse(_ type: CGEventType, _ point: CGPoint) -> CGEvent? {
      CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
    }
    let prepared: [CGEvent?]
    switch action {
    case let .move(x, y):
      // A stream of moves must not suppress the owner's own mouse and keyboard.
      source.localEventsSuppressionInterval = 0
      prepared = [mouse(.mouseMoved, Self.point(x, y, in: bounds))]
    case let .tap(x, y):
      let point = Self.point(x, y, in: bounds)
      prepared = [mouse(.leftMouseDown, point), mouse(.leftMouseUp, point)]
    case let .drag(x, y, x2, y2):
      let origin = Self.point(x, y, in: bounds)
      let destination = Self.point(x2, y2, in: bounds)
      prepared = [mouse(.leftMouseDown, origin), mouse(.leftMouseDragged, destination), mouse(.leftMouseUp, destination)]
    case let .scroll(x, y, delta):
      let point = Self.point(x, y, in: bounds)
      let scroll = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
        wheel1: Int32(delta), wheel2: 0, wheel3: 0)
      scroll?.location = point
      prepared = [mouse(.mouseMoved, point), scroll]
    }
    let events = prepared.compactMap { $0 }
    guard events.count == prepared.count else { return }
    for event in events {
      event.setIntegerValueField(.eventSourceUserData, value: Self.sourceMarker)
      event.flags = []
      event.post(tap: .cgSessionEventTap)
    }
  }
}
