// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import ObjectiveC

/// Owns a temporary display for a locally approved Pairhop session.
/// CoreGraphics does not publish this interface. Keep lookups optional so a
/// macOS version without the required methods can still use physical displays.
@MainActor final class PairhopVirtualDisplay {
  enum Failure: LocalizedError {
    case unavailable, configuration
    var errorDescription: String? {
      switch self {
      case .unavailable: return "This version of macOS does not support a Pairhop virtual display."
      case .configuration: return "macOS could not start the Pairhop virtual display."
      }
    }
  }

  let displayID: CGDirectDisplayID
  private var display: AnyObject?

  private struct Interface {
    let descriptor: NSObject.Type
    let settings: NSObject.Type
    let display: AnyClass
    let mode: AnyClass
    let queue: String

    init?() {
      guard let descriptor = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
        let settings = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
        let display = NSClassFromString("CGVirtualDisplay"),
        let mode = NSClassFromString("CGVirtualDisplayMode") else { return nil }

      let queue = class_getInstanceMethod(descriptor, NSSelectorFromString("setQueue:")) != nil
        ? "setQueue:" : "setDispatchQueue:"
      guard Self.has(descriptor, [queue, "setName:", "setMaxPixelsWide:", "setMaxPixelsHigh:",
          "setVendorID:", "setProductID:", "setSerialNum:", "setSizeInMillimeters:"]),
        Self.has(display, ["initWithDescriptor:", "applySettings:", "displayID"]),
        Self.has(mode, ["initWithWidth:height:refreshRate:"]),
        Self.has(settings, ["setModes:", "setHiDPI:"]),
        class_getClassMethod(display, NSSelectorFromString("alloc")) != nil,
        class_getClassMethod(mode, NSSelectorFromString("alloc")) != nil else { return nil }
      self.descriptor = descriptor
      self.settings = settings
      self.display = display
      self.mode = mode
      self.queue = queue
    }

    private static func has(_ type: AnyClass, _ selectors: [String]) -> Bool {
      selectors.allSatisfy { class_getInstanceMethod(type, NSSelectorFromString($0)) != nil }
    }
  }

  static var isSupported: Bool { Interface() != nil }

  init() throws {
    guard let api = Interface() else { throw Failure.unavailable }
    let descriptor = api.descriptor.init()
    let width: UInt32 = 1920
    let height: UInt32 = 1080
    let serial = UInt32.random(in: 1...UInt32.max)
    Self.setObject(descriptor, api.queue, DispatchQueue.global(qos: .userInitiated) as AnyObject)
    Self.setObject(descriptor, "setName:", "Pairhop Display" as NSString)
    for (setter, value) in [
      ("setMaxPixelsWide:", width), ("setMaxPixelsHigh:", height),
      ("setVendorID:", 0x5048), ("setProductID:", 1), ("setSerialNum:", serial)
    ] {
      Self.setNumber(descriptor, setter, value)
    }
    if class_getInstanceMethod(api.descriptor, NSSelectorFromString("setSerialNumber:")) != nil {
      Self.setNumber(descriptor, "setSerialNumber:", serial)
    }
    Self.setSize(descriptor, "setSizeInMillimeters:", CGSize(width: 510, height: 287))
    let settings = api.settings.init()
    Self.setNumber(settings, "setHiDPI:", 0)
    let makeMode = NSSelectorFromString("initWithWidth:height:refreshRate:")
    let modeInit = unsafeBitCast(class_getMethodImplementation(api.mode, makeMode),
      to: (@convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?).self)
    guard let modeAllocated = Self.allocate(api.mode),
      let mode = modeInit(modeAllocated.takeUnretainedValue(), makeMode, width, height, 60)?.takeRetainedValue()
    else { throw Failure.configuration }
    Self.setObject(settings, "setModes:", [mode] as NSArray)

    let makeDisplay = NSSelectorFromString("initWithDescriptor:")
    let displayInit = unsafeBitCast(class_getMethodImplementation(api.display, makeDisplay),
      to: (@convention(c) (AnyObject, Selector, AnyObject) -> Unmanaged<AnyObject>?).self)
    guard let displayAllocated = Self.allocate(api.display),
      let display = displayInit(displayAllocated.takeUnretainedValue(), makeDisplay, descriptor)?.takeRetainedValue()
    else { throw Failure.configuration }

    let apply = NSSelectorFromString("applySettings:")
    let applySettings = unsafeBitCast(class_getMethodImplementation(api.display, apply),
      to: (@convention(c) (AnyObject, Selector, AnyObject) -> ObjCBool).self)
    guard applySettings(display, apply, settings).boolValue else { throw Failure.configuration }
    let getID = NSSelectorFromString("displayID")
    let id = unsafeBitCast(class_getMethodImplementation(api.display, getID),
      to: (@convention(c) (AnyObject, Selector) -> CGDirectDisplayID).self)(display, getID)
    guard id != kCGNullDirectDisplay else { throw Failure.configuration }

    self.display = display
    displayID = id
  }

  /// The Window Server removes the display when the display object is released.
  func close() { display = nil }

  private static func allocate(_ type: AnyClass) -> Unmanaged<AnyObject>? {
    let selector = NSSelectorFromString("alloc")
    guard let method = class_getClassMethod(type, selector) else { return nil }
    let alloc = unsafeBitCast(method_getImplementation(method),
      to: (@convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?).self)
    return alloc(type, selector)
  }

  private static func setObject(_ object: NSObject, _ name: String, _ value: AnyObject) {
    let selector = NSSelectorFromString(name)
    let set = unsafeBitCast(object.method(for: selector),
      to: (@convention(c) (AnyObject, Selector, AnyObject) -> Void).self)
    set(object, selector, value)
  }

  private static func setNumber(_ object: NSObject, _ name: String, _ value: UInt32) {
    let selector = NSSelectorFromString(name)
    let set = unsafeBitCast(object.method(for: selector),
      to: (@convention(c) (AnyObject, Selector, UInt32) -> Void).self)
    set(object, selector, value)
  }

  private static func setSize(_ object: NSObject, _ name: String, _ value: CGSize) {
    let selector = NSSelectorFromString(name)
    let set = unsafeBitCast(object.method(for: selector),
      to: (@convention(c) (AnyObject, Selector, CGSize) -> Void).self)
    set(object, selector, value)
  }
}
