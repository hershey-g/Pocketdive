// SPDX-License-Identifier: GPL-3.0-only
import CoreAudio
import Foundation

enum Inputs {
  static let system = AudioObjectID(kAudioObjectSystemObject)
  static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    .init(
      mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
  }
  static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
    var a = property(selector)
    var n = UInt32(MemoryLayout<CFString?>.size)
    var s: Unmanaged<CFString>?
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &s) == noErr else { return nil }
    return s?.takeRetainedValue() as String?
  }
  static var devices: [AudioDeviceID] {
    var a = property(kAudioHardwarePropertyDevices)
    var n: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(n) / 4)
    guard AudioObjectGetPropertyData(system, &a, 0, nil, &n, &ids) == noErr else { return [] }
    return ids
  }
  static let cableName = "BlackHole 2ch"
  static var cable: AudioDeviceID? {
    devices.first { string($0, kAudioObjectPropertyName) == cableName }
  }
  static var current: AudioDeviceID {
    var a = property(kAudioHardwarePropertyDefaultInputDevice)
    var n: UInt32 = 4
    var id: AudioDeviceID = 0
    _ = AudioObjectGetPropertyData(system, &a, 0, nil, &n, &id)
    return id
  }
  static func select(_ id: AudioDeviceID) -> Bool {
    var a = property(kAudioHardwarePropertyDefaultInputDevice)
    var value = id
    return AudioObjectSetPropertyData(system, &a, 0, nil, 4, &value) == noErr
  }
  static let saved = "inputBeforePocketdive"
  /// Pocketdive made the phone cable the Mac's input and has not handed it back.
  static var claimed: Bool { UserDefaults.standard.string(forKey: saved) != nil }
  /// Pocketdive claimed the cable and it really is the Mac's input right now. Only then may a
  /// stop press Mute in Skydive: a leftover claim never touches a Skydive on the person's own mic.
  static var holdsCable: Bool {
    let active = current
    return claimed && active != 0 && (string(active, kAudioObjectPropertyName) == cableName || active == cable)
  }
  /// A failed read cannot prove the user picked another input.
  static var needsMuteConfirmation: Bool {
    guard claimed else { return false }
    let active = current
    guard active != 0, let name = string(active, kAudioObjectPropertyName), !name.isEmpty else { return true }
    return name == cableName
  }
  static func transport(_ id: AudioDeviceID) -> UInt32? {
    var a = property(kAudioDevicePropertyTransportType)
    var n: UInt32 = 4
    var value: UInt32 = 0
    guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &value) == noErr else { return nil }
    return value
  }
  static func hasInput(_ id: AudioDeviceID) -> Bool {
    var a = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain)
    var n: UInt32 = 0
    return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr && n > 0
  }
  static var inputDevices: [InputDevice] {
    devices.compactMap { id in
      guard let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
      return InputDevice(
        id: id, uid: uid, builtIn: transport(id) == kAudioDeviceTransportTypeBuiltIn,
        hasInput: hasInput(id))
    }
  }
  static func activate() -> Bool {
    guard let target = cable else { return false }
    let old = current
    if old == target {
      // Already on the cable: nothing to go back to, so go to the built-in mic.
      if !claimed { UserDefaults.standard.set(InputRestore.builtInMarker, forKey: saved) }
      return true
    }
    guard let uid = string(old, kAudioDevicePropertyDeviceUID) else { return false }
    UserDefaults.standard.set(uid, forKey: saved)
    if select(target) { return true }
    UserDefaults.standard.removeObject(forKey: saved)
    return false
  }
  @discardableResult static func restore() -> InputRestore.Outcome {
    let active = current
    let name = active == 0 ? nil : string(active, kAudioObjectPropertyName)
    let target = name == cableName ? active : cable
    let outcome = InputRestore.decide(
      saved: UserDefaults.standard.string(forKey: saved), current: active, cable: target,
      currentIsKnownOther: name.map { !$0.isEmpty && $0 != cableName } ?? false, devices: inputDevices)
    switch outcome {
    case .nothing, .keptChoice:
      UserDefaults.standard.removeObject(forKey: saved)
    case .saved(let id), .builtIn(let id):
      // Recheck the selected input after discovery, in case the user changed it meanwhile.
      guard current == active, select(id), current == id else { return .unavailable }
      UserDefaults.standard.removeObject(forKey: saved)
    case .unavailable:
      break
    }
    return outcome
  }
}
