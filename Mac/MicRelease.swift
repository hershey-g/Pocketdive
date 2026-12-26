// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import CoreAudio
import Foundation

// Giving the Mac its mic back after the phone was the mic. The decisions are
// plain values with injected readers, so the self-test proves every case
// without touching a real audio device or Skydive.

/// What CoreAudio says about Skydive capturing input. Unknown is never "stopped".
enum Capture: Equatable { case capturing, idle, unknown }

struct AudioProcess: Equatable {
  /// nil = the read failed. "" = the process has no bundle id.
  var bundle: String?
  var pid: Int32
  /// nil = the read failed.
  var input: Bool?
}

enum MicCapture {
  static let prefix = "com.openai."

  static func classify(_ processes: [AudioProcess]?, ownPID: Int32, prefix: String = prefix) -> Capture {
    guard let processes else { return .unknown }
    var unknown = false
    for p in processes where p.pid != ownPID {
      if let bundle = p.bundle, bundle.hasPrefix(prefix) {
        if p.input == true { return .capturing }
        if p.input == nil { unknown = true }
      } else if p.bundle == nil || p.bundle == "" {
        // A process we cannot identify matters only if it might be capturing.
        if p.input != false { unknown = true }
      }
    }
    return unknown ? .unknown : .idle
  }

  static func processes() -> [AudioProcess]? {
    guard #available(macOS 14.2, *) else { return nil }
    var list = Inputs.property(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(Inputs.system, &list, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    if !ids.isEmpty {
      guard AudioObjectGetPropertyData(Inputs.system, &list, 0, nil, &size, &ids) == noErr else { return nil }
    }
    return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).map { id in
      var bundleAddress = Inputs.property(kAudioProcessPropertyBundleID)
      var bundleSize = UInt32(MemoryLayout<CFString?>.size)
      var bundle: Unmanaged<CFString>?
      let bundleOK = AudioObjectGetPropertyData(id, &bundleAddress, 0, nil, &bundleSize, &bundle) == noErr
      var inputAddress = Inputs.property(kAudioProcessPropertyIsRunningInput)
      var running: UInt32 = 0
      var runningSize: UInt32 = 4
      let inputOK = AudioObjectGetPropertyData(id, &inputAddress, 0, nil, &runningSize, &running) == noErr
      var pidAddress = Inputs.property(kAudioProcessPropertyPID)
      var pid: Int32 = 0
      var pidSize: UInt32 = 4
      _ = AudioObjectGetPropertyData(id, &pidAddress, 0, nil, &pidSize, &pid)
      return AudioProcess(
        bundle: bundleOK ? ((bundle?.takeRetainedValue() as String?) ?? "") : nil, pid: pid,
        input: inputOK ? running != 0 : nil)
    }
  }

  /// Read only. Never changes anything.
  static func read() -> Capture { classify(processes(), ownPID: getpid()) }
}

/// One tick of "has Skydive stopped listening?". Either a stable idle label or
/// CoreAudio showing no capture for several samples in a row confirms it. A
/// visible Mute or pending control always wins over CoreAudio.
struct MicRelease {
  enum Step: Equatable { case wait, press, expand, confirmed }
  struct Sample {
    var running: Bool
    var button: Listening.Action?
    var capture: Capture
    /// An "Expand voice input" control is on screen.
    var canExpand: Bool
    /// Seconds on a steady clock. Only the quiet stretch is measured with it.
    var now: TimeInterval = 0
  }
  /// CoreAudio must show no capture for this long, in a row, before it confirms a stop. It is
  /// shorter than finish()'s window (about 4 seconds), so a Skydive that is still connecting
  /// (not capturing yet) is not mistaken for a stopped one.
  static let quietSeconds: TimeInterval = 2
  static let quietNeeded = 3
  static let menuQuietSeconds: TimeInterval = 8
  private let quietHold: TimeInterval
  private var quietSince: TimeInterval?
  private var labels: StopListening
  private var quiet = 0
  private var capturing = 0
  private var ticks = 0
  private let minimumTicks: Int
  private(set) var expanded = false

  init(starting: Bool, quiet: TimeInterval = MicRelease.quietSeconds) {
    quietHold = quiet
    labels = StopListening(starting: starting)
    minimumTicks = starting ? 12 : 4
  }

  mutating func check(_ s: Sample) -> Step {
    ticks += 1
    guard s.running else { return .confirmed }
    if let state = s.button {
      quiet = 0
      quietSince = nil
      capturing = 0
      switch labels.check(state) {
      case .confirmed: return .confirmed
      case .press: return .press
      case .wait: return .wait
      }
    }
    _ = labels.check(nil)
    switch s.capture {
    case .idle:
      capturing = 0
      quiet += 1
      if quietSince == nil { quietSince = s.now }
      let held = s.now - (quietSince ?? s.now) >= quietHold
      return held && quiet >= Self.quietNeeded && ticks >= minimumTicks ? .confirmed : .wait
    case .unknown:
      quiet = 0
      quietSince = nil
      capturing = 0
      return .wait
    case .capturing:
      quiet = 0
      quietSince = nil
      capturing += 1
      return capturing >= 2 && s.canExpand && !expanded ? .expand : .wait
    }
  }

  mutating func pressed(_ state: Listening.Action) { labels.pressed(state) }
  mutating func expandedOnce() { expanded = true }
}

/// At most one watch. A new watch replaces the old one and cancel() stops it.
@MainActor final class ReleaseWatch {
  private var task: Task<Void, Never>?
  private var generation = 0
  var active: Bool { task != nil }
  func cancel() {
    generation += 1
    task?.cancel()
    task = nil
  }
  /// `step` returns true once the mic is confirmed released. `done` runs once after that.
  func start(
    every: Duration, step: @escaping @MainActor () -> Bool, done: @escaping @MainActor () -> Void
  ) {
    cancel()
    let mine = generation
    task = Task { [weak self] in
      while true {
        do { try await Task.sleep(for: every) } catch { return }
        guard let self, !Task.isCancelled, mine == generation else { return }
        if step() {
          task = nil
          done()
          return
        }
      }
    }
  }
}

/// Where the input goes back to. Pure, so every case is a test.
struct InputDevice: Equatable {
  var id: UInt32
  var uid: String
  var builtIn: Bool
  var hasInput: Bool
}

enum InputRestore {
  enum Outcome: Equatable {
    case nothing, keptChoice, unavailable
    case saved(UInt32), builtIn(UInt32)
    static let allLines = [nothing, keptChoice, unavailable, saved(0), builtIn(0)].map(\.line)
    var line: String {
      switch self {
      case .nothing: return "mic restore: nothing saved"
      case .keptChoice: return "mic kept: other input chosen"
      case .unavailable: return "mic restore failed: no input found"
      case .saved: return "mic restored"
      case .builtIn: return "mic restored to built-in"
      }
    }
  }
  /// Saved as the input to go back to when the phone cable was already the input.
  static let builtInMarker = "pocketdive.built-in"

  static func decide(
    saved: String?, current: UInt32, cable: UInt32?, currentIsKnownOther: Bool = false,
    devices: [InputDevice]
  ) -> Outcome {
    guard let saved else { return .nothing }
    // Preserve the saved device when Core Audio cannot tell us what is selected.
    guard current != 0 else { return .unavailable }
    guard let cable else { return currentIsKnownOther ? .keptChoice : .unavailable }
    // The person picked another input during the session: their choice stands.
    guard current == cable else { return .keptChoice }
    if saved != builtInMarker,
      let old = devices.first(where: { $0.uid == saved && $0.hasInput && $0.id != cable })
    {
      return .saved(old.id)
    }
    if let mic = devices.first(where: { $0.builtIn && $0.hasInput && $0.id != cable }) {
      return .builtIn(mic.id)
    }
    return .unavailable
  }
}

/// The audio calls the release logic makes. Production uses `live`. Only a self-test model may
/// swap it (see Model.useMic), so nothing outside testMode can reach a fake.
struct MicIO {
  var claimed: () -> Bool
  var holdsCable: () -> Bool
  var needsMuteConfirmation: () -> Bool
  var restore: () -> InputRestore.Outcome
  var activate: () -> Bool
  static let live = MicIO(
    claimed: { Inputs.claimed }, holdsCable: { Inputs.holdsCable },
    needsMuteConfirmation: { Inputs.needsMuteConfirmation }, restore: { Inputs.restore() },
    activate: { Inputs.activate() })
}

@MainActor extension Model {
  static let waitingNotice = "Waiting for Skydive to mute before switching back to the Mac mic."
  static let launchWatch = ReleaseWatch()
  static let restoreFailedNotice = "Couldn’t switch back to the Mac mic yet. Pairhop will retry."

  /// Stops any pending hand back. Phone voice coming back on, or quit.
  func cancelRelease() {
    listening.watch.cancel()
    Model.launchWatch.cancel()
    restoreRetry.cancel()
    clearMicRecoveryNotice()
  }

  private func setMicRecoveryNotice(_ text: String) {
    micRecoveryNotice = text
    notice = text
  }

  private func clearMicRecoveryNotice() {
    micRecoveryNotice = nil
    if notice == Model.waitingNotice || notice == Model.restoreFailedNotice { notice = "" }
  }

  /// Put the input back and say so. Clears only our own waiting notice. When there is no
  /// input to go back to, keep trying while the cable is still the input (a mic plugged back in fixes it).
  func releaseInput() {
    let outcome = mic.restore()
    trace(outcome.line)
    if outcome == .unavailable {
      setMicRecoveryNotice(Model.restoreFailedNotice)
      var needsFreshConfirmation = false
      restoreRetry.start(
        every: restoreRetryEvery,
        step: { [weak self] in
          guard let self else { return true }
          if mic.needsMuteConfirmation() && !listening.stillMuted() {
            needsFreshConfirmation = true
            return true
          }
          let again = mic.restore()
          if again != .unavailable { trace(again.line) }
          return again != .unavailable
        },
        done: { [weak self] in
          guard let self else { return }
          if needsFreshConfirmation { watchRelease(permitMutePress: false) }
          else { clearMicRecoveryNotice() }
        })
    } else {
      restoreRetry.cancel()
      clearMicRecoveryNotice()
    }
  }

  /// Skydive may still be listening: keep the cable, check about once a second,
  /// restore when confirmed. Tells nobody else.
  func watchRelease(permitMutePress: Bool = true) {
    trace("mic waiting for skydive")
    setMicRecoveryNotice(Model.waitingNotice)
    listening.trace = { [weak self] in self?.trace($0) }
    listening.watchRelease(every: releaseWatchEvery, mayPress: { [weak self] in
      permitMutePress && self?.mic.holdsCable() == true
    }) { [weak self] in
      // With "use the phone" off the phone's voice may still be live; the Mac mic still comes back.
      guard let self, !voice || !automatic else { return }
      releaseInput()
    }
  }

  /// A quit or crash that left the cable selected: hand the input back once
  /// Skydive is confirmed not capturing, even if Skydive is open. Presses nothing.
  static func releaseAtLaunch(
    running: @escaping () -> Bool = {
      !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty
    },
    claimed: () -> Bool = { Inputs.claimed },
    capture: @escaping () -> Capture = MicCapture.read,
    every: Duration = .seconds(1),
    retryEvery: Duration = .seconds(3),
    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    restore: @escaping () -> InputRestore.Outcome = { Inputs.restore() },
    log: @escaping (String) -> Void = { PairingTrace.logger.notice("\($0, privacy: .public)") }
  ) {
    guard claimed() else { return }
    func finish() {
      let outcome = restore()
      log(outcome.line)
      // No input to go back to yet: keep trying while the cable is still the input.
      guard outcome == .unavailable else { return }
      var retryCheck = MicRelease(starting: false)
      launchWatch.start(
        every: retryEvery,
        step: {
          let sample = MicRelease.Sample(
            running: running(), button: nil, capture: capture(), canExpand: false, now: clock())
          guard retryCheck.check(sample) == .confirmed else { return false }
          return restore() != .unavailable
        },
        done: { log("mic restored") })

    }
    guard running() else { finish(); return }
    var check = MicRelease(starting: false)
    log("mic waiting for skydive")
    launchWatch.start(
      every: every,
      step: {
        let sample = MicRelease.Sample(
          running: running(), button: nil, capture: capture(), canExpand: false, now: clock())
        return check.check(sample) == .confirmed
      }, done: { finish() })
  }
}
