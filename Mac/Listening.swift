// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Carbon

@MainActor final class Listening {
  enum Action { case start, stop, pending }
  enum RemoteStatus: String { case idle, starting, listening, unconfirmed }
  private var remoteStatus: RemoteStatus = .idle {
    didSet { if remoteStatus != oldValue { remoteStatusChanged?() } }
  }
  var remoteStatusChanged: (() -> Void)?
  private var locallyStoppingRemoteVoice = false
  /// Capture dropped after being confirmed. One sample back is not yet stable.
  private var captureLapsed = false
  /// The last passive observation was not idle: keep looking until idle is verified.
  private var unsettled = false
  private var observedSamples = 0

  /// A new voice turn or viewer session must prove capture again.
  func resetObservation() {
    unsettled = false
    observedSamples = 0
  }

  /// Recheck capture while a private viewer is sending voice. On supported
  /// systems a stale Mute button alone is insufficient evidence of capture.
  /// Phone voice that no start is tracking ("sync Skydive" off) is only observed: nothing is
  /// opened or pressed. `poll` marks a timed sample, the only kind that counts toward stable.
  func privateViewerStatus(voice: Bool, syncing: Bool, poll: Bool) -> RemoteStatus {
    // The turn is over and no stop is outstanding: a later session is not ours to report.
    if !voice, !stopping, !watch.active, pendingCheck == nil { unsettled = false }
    if unsettled || voice && (!syncing || remoteStatus == .idle) {
      let seen = passiveStatus(poll: poll)
      unsettled = seen != .idle
      return seen
    }
    if locallyStoppingRemoteVoice {
      guard control()?.0 == .start else { return .unconfirmed }
      if #available(macOS 14.2, *), startupCapture() != .idle { return .unconfirmed }
      return .idle
    }
    guard remoteStatus == .listening else { return remoteStatus }
    let seen = observedStatus()
    guard seen == .listening else {
      captureLapsed = true
      return seen
    }
    if captureLapsed {
      captureLapsed = false
      return .unconfirmed
    }
    return .listening
  }
  private func passiveStatus(poll: Bool) -> RemoteStatus {
    var idle = false
    var capturing = false
    if stopping || watch.active {
      // A stop is still being confirmed.
    } else if !runningReader() {
      idle = true
    } else {
      let button = control()?.0
      if #available(macOS 14.2, *) {
        let capture = startupCapture()
        idle = capture == .idle && button != .pending
        capturing = capture == .capturing && button != .pending
      } else {
        idle = button == .start
        capturing = button == .stop
      }
    }
    guard capturing, cableCurrent() else {
      observedSamples = 0
      return idle ? .idle : .unconfirmed
    }
    if poll { observedSamples = min(observedSamples + 1, 2) }
    return observedSamples == 2 ? .listening : .unconfirmed
  }
  private func observedStatus() -> RemoteStatus {
    guard cableCurrent() else { return .unconfirmed }
    if #available(macOS 14.2, *) {
      switch startupCapture() {
      case .capturing: return .listening
      case .idle: return .idle
      case .unknown: return .unconfirmed
      }
    }
    switch control()?.0 {
    case .stop: return .listening
    case .start: return .idle
    default: return .unconfirmed
    }
  }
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
  /// An exact Session menu item, only when enabled. A Skydive with no window has no mic button.
  /// Only the menu bar is read. Callers ask for "Start Voice", "Stop Voice" or "Show Composer".
  func sessionItem(_ title: String) -> AXUIElement? {
    guard AXIsProcessTrusted(),
      let app = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.openai.sky.dive"
      ).first
    else { return nil }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 0.25)
    guard let value = attr(root, kAXMenuBarAttribute), CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    func child(_ el: AXUIElement, _ role: String, _ title: String? = nil) -> AXUIElement? {
      (attr(el, kAXChildrenAttribute) as? [AXUIElement])?.first {
        attr($0, kAXRoleAttribute) as? String == role
          && (title == nil || attr($0, kAXTitleAttribute) as? String == title)
      }
    }
    guard let session = child(value as! AXUIElement, kAXMenuBarItemRole, "Session"),
      let menu = child(session, kAXMenuRole),
      let item = child(menu, kAXMenuItemRole, title),
      attr(item, kAXEnabledAttribute) as? Bool == true
    else { return nil }
    return item
  }
  private func menuControl() -> AXUIElement? { sandboxed ? menuReader?() : sessionItem("Start Voice") }
  private func menuStopControl() -> AXUIElement? { sandboxed ? menuStopReader?() : sessionItem("Stop Voice") }
  private func composerControl() -> AXUIElement? { sandboxed ? composerReader?() : sessionItem("Show Composer") }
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
      if managed, remoteStatus != .idle {
        locallyStoppingRemoteVoice = true
        remoteStatus = .unconfirmed
      }
      return
    }
    start(remote: false)
  }
  /// Only phone voice coming back on (`remote`) ends a pending hand back. The person's own
  /// hotkey start leaves the watch running (it stops pressing Mute, and restores the input
  /// once Skydive stops), so the input is never left on the cable with nothing watching.
  /// `open` is set only for a connected phone that may talk: ChatGPT and Skydive are opened as
  /// needed, and no keyboard shortcut is ever posted for it.
  func start(remote: Bool, open: Bool = false) {
    if remote {
      watch.cancel()
      pendingCheck = nil
      quiet = false
    } else {
      // A stop is being confirmed: leave it to finish, it ends in a restore or a watch.
      guard !stopping else { return }
      if watch.active || pendingCheck != nil { quiet = true }
    }
    // An explicit phone restart can overlap the previous Mute acknowledgement.
    let restarting = remote && stopping
    work?.cancel()
    stopping = false
    listening = false
    locallyStoppingRemoteVoice = false
    if remote { managed = true }
    // The person's hotkey during a phone voice turn is verified like a phone start.
    // Not while an ended turn still waits for its release (`quiet`).
    let tracked = remote || (managed && !quiet)
    if tracked {
      unsettled = false
      captureLapsed = false
      remoteStatus = .starting
    }
    work = Task { [weak self] in
      guard let self else { return }
      defer {
        if tracked, !Task.isCancelled, remoteStatus == .starting { remoteStatus = .unconfirmed }
      }
      guard trusted else {
        report?("Allow Pairhop in Accessibility to operate Skydive’s microphone button.")
        return
      }
      // A menu start stands for the one Start of this unmute, even if the voice event repeats.
      var requested = false
      if remote {
        // Observe an existing connection before waiting, so a mute while the
        // route settles cannot turn into a new Start request.
        if !restarting, let state = control()?.0 { requested = requested || state != .start }
        // CoreAudio can report the new default before clients finish switching.
        // Wait for five consecutive samples (500 ms), restarting on route churn.
        var selected = 0
        for _ in 0..<10 {
          guard !Task.isCancelled else { return }
          selected = cableCurrent() ? selected + 1 : 0
          if selected == 5 { break }
          do { try await Task.sleep(for: startStep) } catch { return }
        }
        guard !Task.isCancelled else { return }
        guard selected == 5, cableCurrent() else {
          report?("Skydive stayed muted. In Settings → Advanced, turn on “Use connected device as Mac mic” and try again.")
          // This unmute already cancelled the earlier release, so end our menu voice here.
          await abandonMenuVoice()
          return
        }
        // A menu voice from an earlier unmute is still being stopped: let it end before any Start.
        if menuOwned && !menuStarted && control() == nil
          && (menuStopSent || startupCapture() == .idle && menuStopControl() != nil)
        {
          guard await menuVoiceEnded(looks: 40, every: startStep) else {
            if !Task.isCancelled { report?("Check Skydive. Its voice session hasn’t stopped.") }
            return
          }
        }
        requested = requested || menuStarted
      }
      var launched = false
      if open, let apps = appControl {
        if !apps.running(.chatGPT), let url = apps.url(.chatGPT) {
          trace?("mic opening chatgpt")
          // Skydive may still work on its own, so a failure here does not end the start.
          if await apps.open(.chatGPT, url, false) { launched = true } else { trace?("mic chatgpt open failed") }
          guard !Task.isCancelled else { return }
        }
        // Not running, hidden, or running with its window closed.
        let noControl = control() == nil
        if !apps.running(.skydive) || apps.hidden(.skydive) || noControl,
          let url = apps.url(.skydive)
        {
          trace?("mic opening skydive")
          // Only a missing window brings Skydive to the front: it may not draw one behind.
          // Not again for a repeated voice event: `requested` means this unmute already has its start.
          let ok = await apps.open(.skydive, url, noControl && !requested)
          // Muted or disconnected while it was opening: press nothing.
          guard !Task.isCancelled else { return }
          guard ok else {
            trace?("mic skydive open failed")
            report?("Couldn’t open Skydive. Open it on your Mac and try again.")
            return
          }
          launched = true
        }
        if launched {
          for _ in 0..<40 where !runningReader() {
            do { try await Task.sleep(for: startStep) } catch { return }
          }
        }
      }
      guard runningReader() else {
        report?("Open Skydive in ChatGPT first.")
        return
      }
      if !open && !requested && control() == nil && !sandboxed {
        // Open the launcher once. Never send a blind Command-D to the front app.
        for down in [true, false] {
          let e = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
          e?.flags = .maskControl
          e?.post(tap: .cghidEventTap)
        }
      }
      var pressedStart = false
      var menuUnsupported = false
      var stable = 0
      var sawControl = false
      var missing = 0
      var revealed = false
      let deadline = ContinuousClock.now + startLimit
      // A cold start takes longer to show its controls.
      for _ in 0..<(launched ? 160 : 40) {
        guard !Task.isCancelled else { return }
        guard ContinuousClock.now < deadline else { break }
        let current = control()
        if current == nil { missing += 1 } else { sawControl = true }
        if remote && !cableCurrent() {
          // Cancel only a start we just initiated, never an existing local session.
          if pressedStart, let (state, button) = current, state != .start {
            _ = press(button)
          }
          trace?("mic startup route changed")
          report?("Mac input changed. Check the microphone before starting again.")
          await abandonMenuVoice()
          return
        }
        if let (state, b) = current, state == .start, !requested {
          requested = press(b)
          if !requested { break }
          pressedStart = true
          if remote { trace?("mic startup requested") }
        }
        // No composer: ask Skydive to show it, once. "Hide Composer" never matches.
        if open && remote && !revealed && !sawControl && missing >= 4 && trusted
          && startupCapture() != .capturing, let item = composerControl()
        {
          revealed = true
          missing = 0  // Give its button time to appear before the menu start below.
          if pressMenu(item, count: &composerPresses) { trace?("mic startup composer requested") }
        }
        // A phone unmute with no mic button anywhere: use the menu, once per unmute. A window
        // that is only slow to appear gets a moment first.
        if open && remote && !requested && !sawControl && !menuStarted && missing >= 8 && trusted
          && startupCapture() != .capturing, let item = menuControl()
        {
          if !windowlessSupported {
            // Never start what could not be confirmed. A window may still appear.
            menuUnsupported = true
          } else {
            requested = true
            menuStarted = true
            // Owned even if the press reports failure: AX can time out after the action landed.
            menuOwned = true
            menuConfirmed = false
            menuStopSent = false
            guard pressMenu(item, count: &menuPresses) else {
              trace?("mic startup menu press failed")
              break
            }
            pressedStart = true
            trace?("mic startup menu requested")
          }
        }
        if let state = current?.0, state != .start {
          // A pending or live connection returning to idle can be a manual mute.
          // Never press Start a second time during this request.
          requested = true
        }
        // With no window there is no button to read: only CoreAudio showing Skydive capturing
        // counts, never an unknown reading.
        let windowless = open && remote && current == nil && !sawControl && startupCapture() == .capturing
        if current?.0 == .stop || windowless {
          if !remote {
            listening = true
            report?("")
            if !tracked { return }
          }
          // The Mute button can appear for a single tick on a failed cold start.
          let capture: Capture = windowless ? .capturing : startupCapture()
          let active: Bool
          if #available(macOS 14.2, *) { active = capture == .capturing && cableCurrent() }
          else { active = cableCurrent() }
          stable = active ? stable + 1 : 0
          if stable >= 4 {
            listening = true
            if menuOwned { menuConfirmed = true }
            remoteStatus = .listening
            trace?(capture == .capturing ? "mic startup capture confirmed" : "mic startup control stable")
            if remote { ready?() }
            report?("")
            return
          }
        } else {
          stable = 0
        }
        do { try await Task.sleep(for: startStep) } catch { return }
      }
      if remote { trace?("mic startup unconfirmed") }
      if !Task.isCancelled, remote || !listening {
        report?(
          menuUnsupported && !sawControl
            ? "Open the Skydive window on your Mac, then unmute again. Starting voice without it needs macOS 14.2 or later."
            : "Check Skydive. Listening couldn’t be confirmed.")
      }
      if remote { await abandonMenuVoice() }
    }
  }
  private func pressMenu(_ item: AXUIElement, count: inout Int) -> Bool {
    if sandboxed { count += 1; return true }
    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
  }
  /// Press Stop Voice for a session Pairhop started, once unless the press fails.
  /// True while the item is still enabled, so the session has not ended.
  private func pressOwnedStop(mayPress: Bool) -> Bool {
    revokeConfirmedVoice(mayPress: mayPress)
    guard menuOwned, let item = menuStopControl() else { return false }
    if !menuStopSent {
      menuStopSent = pressMenu(item, count: &menuStopPresses)
      if menuStopSent { trace?("mic menu stop requested") }
    }
    return true
  }
  /// A confirmed voice whose input the person has since taken back is theirs: never stop it.
  /// A start still unconfirmed stays ours to cancel.
  private func revokeConfirmedVoice(mayPress: Bool) {
    guard menuConfirmed && !mayPress else { return }
    menuStarted = false
    forgetMenuVoice()
  }
  /// Startup gave up or lost its route: end the voice Pairhop started from the menu. Stop Voice
  /// can be enabled late, so look for a while. A later release looks again.
  private func abandonMenuVoice() async {
    if menuOwned && remoteStatus == .starting && !Task.isCancelled { remoteStatus = .unconfirmed }
    guard control() == nil else { return }
    _ = await menuVoiceEnded(looks: 32, every: finishStep)
  }
  /// Stop our menu voice and give up ownership once it is gone on several looks in a row. One
  /// missing item can be a slow AX read. False leaves it owned for a later release.
  private func menuVoiceEnded(looks: Int, every: Duration) async -> Bool {
    var clear = 0
    for _ in 0..<looks {
      guard menuOwned, !Task.isCancelled else { return false }
      if !runningReader() { clear = 4 }
      else if pressOwnedStop(mayPress: cableCurrent()) || startupCapture() == .capturing { clear = 0 }
      else if menuStopSent { clear += 1 }
      if clear >= 4 {
        forgetMenuVoice()
        return true
      }
      do { try await Task.sleep(for: every) } catch { return false }
    }
    return false
  }
  private func forgetMenuVoice() {
    menuOwned = false
    menuConfirmed = false
    menuStopSent = false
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
  /// Self-test counter for menu presses skipped because `sandboxed`.
  private(set) var menuPresses = 0
  var menuReader: (() -> AXUIElement?)?
  var menuStopReader: (() -> AXUIElement?)?
  var composerReader: (() -> AXUIElement?)?
  private(set) var menuStopPresses = 0
  private(set) var composerPresses = 0
  /// Set by a menu start until the next stop, so a repeated voice event cannot press it again.
  private var menuStarted = false
  /// Pairhop started the menu voice and no stop is confirmed yet. Only then is Stop Voice pressed.
  private var menuOwned = false
  private var menuStopSent = false
  /// The owned menu voice was confirmed listening at least once.
  private var menuConfirmed = false
  /// A menu start can only be confirmed through CoreAudio's process list. Tests set it.
  var windowlessSupported: Bool = { if #available(macOS 14.2, *) { return true } else { return false } }()
  /// The longest a start keeps looking once the apps are open.
  var startLimit: Duration = .seconds(20)
  /// The person started Skydive themselves while a hand back was pending: the watch no longer
  /// presses Mute (it would fight them) and only waits for Skydive to stop on its own.
  private var quiet = false
  /// Replaceable reader for CoreAudio's view of Skydive capturing. Tests set it.
  var captureReader: () -> Capture = MicCapture.read
  var startStep: Duration = .milliseconds(125)
  private func startupCapture() -> Capture {
    if sandboxed { return captureReader() }
    // A separate OpenAI app using audio must not confirm a Skydive start.
    // Older systems without the process API rely on a stable button alone.
    return MicCapture.classify(MicCapture.processes(), ownPID: getpid(), prefix: "com.openai.sky.dive")
  }
  var runningReader: () -> Bool = {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty
  }
  /// Replaceable app launcher. A sandboxed self-test without one opens nothing.
  var apps: SkydiveApps?
  var appControl: SkydiveApps? { apps ?? (sandboxed ? nil : SkydiveApps.live) }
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
    guard running else { forgetMenuVoice(); return true }
    revokeConfirmedVoice(mayPress: mayPress)
    let current = control()
    var capture = captureReader()
    // With no button, our menu voice needs Stop Voice. Idle audio alone does not end the
    // session, so it cannot confirm while that item is still enabled.
    if current == nil, !quiet, pressOwnedStop(mayPress: mayPress) { capture = .unknown }
    var expand: AXUIElement?
    if current == nil, capture == .capturing, !check.expanded, !sandboxed, !quiet, mayPress { expand = expandButton() }
    switch check.check(
      MicRelease.Sample(
        running: true, button: current?.0, capture: capture, canExpand: expand != nil, now: clock()))
    {
    case .confirmed:
      forgetMenuVoice()
      return true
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
        self?.locallyStoppingRemoteVoice = false
        self?.remoteStatus = .idle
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
    locallyStoppingRemoteVoice = false
    stopping = true
    if remoteStatus != .idle { remoteStatus = .unconfirmed }
    // Each release may press Stop Voice once, even if an earlier press was ignored.
    menuStopSent = false
    // A menu start that never showed it was listening may still be connecting, with no control
    // to cancel it. Ask for a much longer quiet stretch before the Mac mic comes back.
    var check = MicRelease(
      starting: !listening,
      quiet: (menuStarted || menuOwned) && !listening ? MicRelease.menuQuietSeconds : MicRelease.quietSeconds)
    menuStarted = false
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
      if confirmed {
        remoteStatus = .idle
        report?("")
      }
      completion(confirmed)
    }
  }
}
