// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon

@MainActor final class Listening {
  enum Action { case start, stop, pending }
  var work: Task<Void, Never>?
  private(set) var managed = false
  private(set) var stopping = false
  private var listening = false
  var ready: (() -> Void)?
  var hotkey: EventHotKeyRef?
  var report: ((String) -> Void)?
  func register() -> Bool {
    var spec = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let ok = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, _, ctx in
        guard let ctx else { return OSStatus(eventNotHandledErr) }
        let listener = Unmanaged<Listening>.fromOpaque(ctx).takeUnretainedValue()
        Task { @MainActor in listener.toggle() }
        return noErr
      }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
    guard ok == noErr else { return false }
    return RegisterEventHotKey(
      UInt32(kVK_Space), UInt32(controlKey | optionKey),
      EventHotKeyID(signature: 0x5044_4956, id: 1), GetApplicationEventTarget(), 0, &hotkey)
      == noErr
  }
  func attr(_ el: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, key as CFString, &value) == .success else { return nil }
    return value
  }
  func button() -> (Action, AXUIElement)? {
    guard AXIsProcessTrusted(),
      let app = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.openai.sky.dive"
      ).first
    else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.25)
    let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
    var nodes = windows.filter { attr($0, kAXTitleAttribute) as? String == "Skydive Launcher" }
    if nodes.isEmpty { nodes = windows }
    var idle: AXUIElement?
    var remaining = 100
    while let el = nodes.popLast(), remaining > 0 {
      remaining -= 1
      if attr(el, kAXRoleAttribute) as? String == kAXButtonRole {
        for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute] {
          switch attr(el, key) as? String {
          case "Speak to Skydive", "Unmute microphone": idle = el
          case "Mute microphone": return (.stop, el)
          case "Cancel voice connection": return (.pending, el)
          default: break
          }
        }
      }
      if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        nodes.append(contentsOf: children)
      }
    }
    return idle.map { (.start, $0) }
  }
  func press(_ b: AXUIElement) -> Bool {
    // Self-test: nothing is ever pressed. The press is only counted.
    if sandboxed { presses += 1; return true }
    return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
  }
  /// The mic control as the code under test sees it: real Skydive, or the injected reader.
  private func control() -> (Action, AXUIElement)? { sandboxed ? buttonReader?() : button() }
  private var trusted: Bool { sandboxed || AXIsProcessTrusted() }
  func toggle() {
    guard !stopping else { return }
    if let (state, b) = control(), state != .start {
      work?.cancel()
      if !press(b) { report?("Couldn’t mute Skydive. Check its microphone.") }
      return
    }
    start(remote: false)
  }
  /// Only phone voice coming back on (`remote`) ends a pending hand back. The person's own
  /// hotkey start leaves the watch running (it stops pressing Mute, and restores the input
  /// once Skydive stops), so the input is never left on the cable with nothing watching.
  func start(remote: Bool) {
    if remote {
      watch.cancel()
      pendingCheck = nil
      quiet = false
    } else {
      // A stop is being confirmed: leave it to finish, it ends in a restore or a watch.
      guard !stopping else { return }
      if watch.active || pendingCheck != nil { quiet = true }
    }
    work?.cancel()
    stopping = false
    listening = false
    if remote { managed = true }
    work = Task { [weak self] in
      guard let self else { return }
      guard trusted else {
        report?("Allow Pocketdive in Accessibility to operate Skydive’s microphone button.")
        return
      }
      if remote {
        for _ in 0..<12 {
          if cableCurrent() { break }
          try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled else { return }
        guard cableCurrent() else {
          report?("Skydive stayed muted. In Settings → Advanced, turn on “Use connected device as Mac mic” and try again.")
          return
        }
      }
      guard runningReader() else {
        report?("Open Skydive in ChatGPT first.")
        return
      }
      if control() == nil && !sandboxed {
        // Open the launcher once. Never send a blind Command-D to the front app.
        for down in [true, false] {
          let e = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
          e?.flags = .maskControl
          e?.post(tap: .cghidEventTap)
        }
      }
      var requested = false
      for _ in 0..<40 {
        guard !Task.isCancelled else { return }
        if let (state, b) = control() {
          if state == .stop {
            listening = true
            if remote { ready?() }
            report?("")
            return
          }
          if state == .pending { requested = true }
          if state == .start && !requested {
            requested = press(b)
            if !requested { break }
          }
        }
        try? await Task.sleep(for: .milliseconds(125))
      }
      if !Task.isCancelled { report?("Check Skydive. Listening couldn’t be confirmed.") }
    }
  }
  /// "Expand voice input" is the only extra control ever pressed, once, and only
  /// while Skydive is capturing with no mute control on screen.
  func expandButton() -> AXUIElement? {
    guard AXIsProcessTrusted(),
      let app = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.openai.sky.dive"
      ).first
    else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.25)
    let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? []
    var nodes = windows.filter { attr($0, kAXTitleAttribute) as? String == "Skydive Launcher" }
    if nodes.isEmpty { nodes = windows }
    var remaining = 100
    while let el = nodes.popLast(), remaining > 0 {
      remaining -= 1
      if attr(el, kAXRoleAttribute) as? String == kAXButtonRole {
        for key in [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
        where attr(el, key) as? String == "Expand voice input" { return el }
      }
      if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
        nodes.append(contentsOf: children)
      }
    }
    return nil
  }
  /// Replaceable: is the phone cable the Mac's input right now. Tests set it.
  var cableReader: () -> Bool = { if let cable = Inputs.cable { return Inputs.current == cable } else { return false } }
  private func cableCurrent() -> Bool { cableReader() }
  /// Self-test counter: presses that were skipped because `sandboxed`.
  private(set) var presses = 0
  /// The person started Skydive themselves while a hand back was pending: the watch no longer
  /// presses Mute (it would fight them) and only waits for Skydive to stop on its own.
  private var quiet = false
  /// Replaceable reader for CoreAudio's view of Skydive capturing. Tests set it.
  var captureReader: () -> Capture = MicCapture.read
  var runningReader: () -> Bool = {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty
  }
  /// Self-test only: never read or press the real Skydive. Controls come from these readers.
  var sandboxed = false
  var buttonReader: (() -> (Action, AXUIElement)?)?
  /// Seconds on a steady clock. Tests replace it so a 2 second wait takes no real time.
  var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
  /// finish() looks this often, 32 times (about 4 seconds). Tests shorten it.
  var finishStep: Duration = .milliseconds(125)
  let watch = ReleaseWatch()
  var trace: ((String) -> Void)?
  private var pendingCheck: MicRelease?
  // One look at Skydive. True once the stop is confirmed.
  private func sample(_ check: inout MicRelease, mayPress: Bool) -> Bool {
    let running = runningReader()
    guard running else { return true }
    let current = control()
    let capture = captureReader()
    var expand: AXUIElement?
    if current == nil, capture == .capturing, !check.expanded, !sandboxed, !quiet, mayPress { expand = expandButton() }
    switch check.check(
      MicRelease.Sample(
        running: true, button: current?.0, capture: capture, canExpand: expand != nil, now: clock()))
    {
    case .confirmed: return true
    case .press:
      if !quiet, mayPress, let (state, element) = current, state != .start, press(element) { check.pressed(state) }
    case .expand:
      if let expand {
        check.expandedOnce()
        trace?("mic expand voice input")
        _ = press(expand)
      }
    case .wait: break
    }
    return false
  }
  /// Recheck an already confirmed mute before retrying a failed Core Audio write.
  func stillMuted() -> Bool {
    if !runningReader() { return true }
    if let (state, _) = control() { return state == .start }
    return captureReader() == .idle
  }
  /// Keep checking about once a second after finish() could not confirm, then call
  /// `done` once. Starting a new session, a new finish or cancel() ends the watch.
  func watchRelease(
    every: Duration = .seconds(1), mayPress: @escaping () -> Bool = { true }, done: @escaping () -> Void
  ) {
    var check = pendingCheck ?? MicRelease(starting: false)
    pendingCheck = nil
    watch.start(
      every: every,
      step: { [weak self] in
        guard let self else { return true }
        return sample(&check, mayPress: mayPress())
      },
      done: { [weak self] in
        self?.managed = false
        done()
      })
  }
  // Stop and verify by reading Skydive's own controls, or by CoreAudio showing
  // that nothing from OpenAI is capturing. A successful AXPress alone never
  // confirms that the microphone has stopped.
  func finish(
    force: Bool = false, mayPress: @escaping () -> Bool = { true }, completion: @escaping (Bool) -> Void
  ) {
    watch.cancel()
    guard managed || force else { completion(true); return }
    guard !stopping else { return }
    quiet = false
    work?.cancel()
    stopping = true
    var check = MicRelease(starting: !listening)
    let alreadyOff = sample(&check, mayPress: mayPress())
    work = Task { [weak self] in
      guard let self else { return }
      var confirmed = alreadyOff
      for _ in 0..<32 where !confirmed {
        do { try await Task.sleep(for: finishStep) } catch { return }
        guard !Task.isCancelled else { return }
        confirmed = sample(&check, mayPress: mayPress())
      }
      guard !Task.isCancelled else { return }
      stopping = false
      managed = !confirmed
      listening = false
      pendingCheck = confirmed ? nil : check
      // The waiting notice is the Model's to show, and only while a release watch really runs.
      if confirmed { report?("") }
      completion(confirmed)
    }
  }
}
