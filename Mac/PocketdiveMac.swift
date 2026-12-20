// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import CoreImage
import Darwin
import ServiceManagement
import SwiftUI

/// The pairing site. A fork that runs its own copy of Web/ sets PocketdiveSite
/// in Info.plist. Anything but a bare https origin falls back to pocketdive.ai.
let pocketdiveSite = configuredSite(Bundle.main.object(forInfoDictionaryKey: "PocketdiveSite") as? String)

func configuredSite(_ value: String?) -> URL {
  let fallback = URL(string: "https://pocketdive.ai")!
  guard let value, !value.contains("?"), !value.contains("#"), !value.contains("%"), !value.contains("["),
    let u = URLComponents(string: value), u.scheme == "https",
    let host = u.host, host.contains("."), host == host.lowercased(),
    u.port == nil, u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/",
    let site = URL(string: "https://" + host)
  else { return fallback }
  return site
}

func privateAddress() -> String? {
  var first: UnsafeMutablePointer<ifaddrs>?
  guard getifaddrs(&first) == 0, let head = first else { return nil }
  defer { freeifaddrs(head) }
  var candidates = [(String, String)]()
  var cur = first
  while let node = cur {
    let item = node.pointee
    cur = item.ifa_next
    guard item.ifa_flags & UInt32(IFF_UP) != 0, let a = item.ifa_addr,
      a.pointee.sa_family == AF_INET
    else { continue }
    var buffer = [CChar](repeating: 0, count: 64)
    guard getnameinfo(a, socklen_t(a.pointee.sa_len), &buffer, 64, nil, 0, NI_NUMERICHOST) == 0
    else { continue }
    let ip = String(cString: buffer)
    let octets = ip.split(separator: ".").compactMap { Int($0) }
    guard octets.count == 4 else { continue }
    if octets[0] == 10 || ip.hasPrefix("192.168.")
      || (octets[0] == 172 && (16...31).contains(octets[1]))
      || (octets[0] == 100 && (64...127).contains(octets[1]))
    {
      candidates.append((String(cString: item.ifa_name), ip))
    }
  }
  return candidates.first { $0.0 == "en0" }?.1 ?? candidates.first { $0.0.hasPrefix("en") }?.1
    ?? candidates.first?.1
}
func makeCode(_ invitation: String) -> NSImage? {
  guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
  f.setValue(Data(invitation.utf8), forKey: "inputMessage")
  f.setValue("M", forKey: "inputCorrectionLevel")
  guard let raw = f.outputImage else { return nil }
  let img = raw.transformed(by: .init(scaleX: 8, y: 8))
  guard let cg = CIContext().createCGImage(img, from: img.extent) else { return nil }
  return NSImage(cgImage: cg, size: img.extent.size)
}
@MainActor final class Model: ObservableObject {
  @Published var browser = false
  @Published var pocket = false
  @Published var pairing = false
  @Published var verifyingPhone = false
  @Published var phoneDigits = ""
  private var submitted = false
  @Published var recovering = false
  private var activeSession: NSObjectProtocol?
  @Published var privateMode = false
  @Published var screenOK = false
  @Published var accessOK = false
  private var permissionWait: Task<Void, Never>?
  @Published var skydiveOK = false
  @Published var cameraOn = false
  @Published var ended = false
  @Published var viewOnly = false
  private var rotate: Task<Void, Never>?
  // Pairing outlives a closed menu for a short time, so the phone can finish
  // connecting while the person looks away. The digits are still entered only
  // in the open menu.
  private var idleStop: Task<Void, Never>?
  var openPopover: (() -> Void)?
  let preview = PhoneCamera()
  var popoverOpen = false
  // Remote pairing stands in for an open menu, for a Mac the person reaches
  // over Tailscale. See RemotePair.swift.
  var remote = false
  var attending: Bool { popoverOpen || remote }
  @Published var menuHeight: CGFloat = 650
  var closePopover: (() -> Void)?
  /// A code is on screen or the phone is joining. Closing the menu now would
  /// strand the phone, so the menu pops out into its own window instead.
  var pairingPending: Bool { pocket && !connected && (qr != nil || pairing || verifyingPhone) }
  /// Pairing moved into its own window after the menu closed.
  var poppedOut = false
  /// Closing the menu now should keep pairing in a window. Remote pairing runs
  /// without the menu, so it never pops out.
  var shouldPopOut: Bool { pairingPending && popoverOpen && !remote && !poppedOut }
  /// The pairing window was closed: that cancels pairing unless the phone is in.
  func pairWindowClosed() {
    poppedOut = false
    if pocket && !connected { stop() }
    dismissed()
  }
  /// A shown code ran out. An open menu gets a new one; a popped-out window
  /// stops instead of minting codes forever on every Space.
  func codeExpired() {
    if attending && !poppedOut { startPocket() } else {
      let wasOut = poppedOut
      stop()
      if wasOut { closePopover?() }
    }
  }
  var readyForQR: Bool { screenOK && (viewOnly || (skydiveOK && driver && (!autoListen || accessOK))) }
  var needsRestart: Bool { !driver && MicrophoneSetup.installed }
  @Published var installingMic = false
  @Published var installFailed = false
  var showSetup: (() -> Void)?
  var offeredDisplays = 0

  var prompt: NSAlert?
  @Published var running = false
  @Published var connected = false
  let listening = Listening()
  private var stopRequest: String?
  @Published var autoListen = UserDefaults.standard.object(forKey: "autoListen") as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(autoListen, forKey: "autoListen")
      if !autoListen { finishListening() } else if voice { listening.start(remote: true) }
    }
  }
  @Published var voice = false
  @Published var level = 0
  @Published var delay = ""
  @Published var address = privateAddress() ?? "No private network"
  @Published var peer = Host.current().localizedName ?? "This Mac"
  @Published var notice = ""
  @Published var driver = Inputs.cable != nil
  @Published var login = SMAppService.mainApp.status == .enabled
  @Published var qr: NSImage? {
    didSet { if qr == nil { pocketLink = nil; forgetCopiedLink() } }
  }
  /// The link behind the QR, for Copy link (Jump Desktop and other remote
  /// sessions sync the clipboard to the phone).
  private(set) var pocketLink: String?
  @Published var linkCopied = false
  private var copiedChange: Int?
  @Published var automatic = UserDefaults.standard.object(forKey: "automatic") as? Bool ?? true {
    didSet {
      UserDefaults.standard.set(automatic, forKey: "automatic")
      route()
    }
  }
  var status: String {
    if recovering { return "Waiting for iPhone" }
    if pocket { return connected ? "iPhone connected" : "Pair iPhone" }
    if browser { return connected ? "Browser connected" : "Connecting" }
    return running ? (connected ? "Connected" : "Sharing") : "Off"
  }
  var child: Process?
  var input: Pipe?
  var updateIcon: (() -> Void)?
  var testMode = false
  var webReady = false
  func refresh() {
    screenOK = CGPreflightScreenCaptureAccess()
    accessOK = AXIsProcessTrusted()
    skydiveOK = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty

    driver = Inputs.cable != nil
    login = SMAppService.mainApp.status == .enabled
    if notice.hasPrefix("Allow Screen Recording")
      && CGPreflightScreenCaptureAccess()
    {
      notice = ""
    }
    if !running && !browser { address = privateAddress() ?? "No private network" }
  }
  func openSkydiveSetup() {
    // Skydive is its own app. Launch it directly when it is installed; opening
    // ChatGPT does nothing visible when ChatGPT is already open.
    if let skydive = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.sky.dive") {
      NSWorkspace.shared.openApplication(at: skydive, configuration: NSWorkspace.OpenConfiguration())
    } else if let chat = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
      ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.chat") {
      NSWorkspace.shared.open(chat)
    } else {
      NSWorkspace.shared.open(URL(string: "https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac")!)
    }
  }
  func opened() {
    popoverOpen = true
    idleStop?.cancel()
    idleStop = nil
    cancelPermissionWait()
    refresh()
    if skydiveOK && driver && (accessOK || !autoListen) { viewOnly = false }
    if child == nil {
      ended = false
      startPocket()
    }
  }
  var canApprove: Bool {
    pocket && attending && verifyingPhone && !connected && !submitted
      && phoneDigits.utf8.count == 6 && phoneDigits.utf8.allSatisfy { (48...57).contains($0) }
  }
  func approvePhone() {
    guard canApprove, let input else { return }
    let answer = Data("allow \(phoneDigits)\n".utf8)
    phoneDigits = ""
    submitted = true
    verifyingPhone = false
    do { try input.fileHandleForWriting.write(contentsOf: answer) }
    catch { stop() }
  }
  func dismissed() {
    popoverOpen = false
    phoneDigits = ""
    guard pocket && !connected else { return }
    idleStop?.cancel()
    let owner = child
    idleStop = Task { [weak self] in
      try? await Task.sleep(for: .seconds(150))
      guard !Task.isCancelled, let self, !self.attending, self.child === owner,
        self.pocket, !self.connected
      else { return }
      self.stop()
    }
  }
  func continueWithoutVoice() {
    guard child == nil, !installingMic else { return }
    viewOnly = true
    if screenOK { startPocket() }
  }
  func startPocket() {
    guard attending, !privateMode, !running, !browser, !connected, !installingMic else { return }
    let keepRemote = remote
    if pocket { stop() }
    remote = keepRemote
    guard readyForQR, child == nil else { remote = false; return }
    cancelPermissionWait()
    notice = ""
    ended = false
    pocket = true
    // Enumerate all active displays, with the main display first. Never accept
    // an arbitrary Core Graphics display ID from the network.
    let first = CGMainDisplayID()
    let ids = NSScreen.screens.compactMap {
      ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    let all = [first] + ids.filter { $0 != first }
    offeredDisplays = all.count
    let flags = ["-panel", "-pocket", "-displays", all.map { String($0) }.joined(separator: ",")]
    let sync = autoListen && !viewOnly ? ["-sync-voice"] : []
    launch(flags + (testMode ? ["-demo"] : []) + (viewOnly ? ["-no-voice"] : []) + sync)
  }
  func privateSharing(_ active: Bool) {
    if pocket && !connected { stop() }
    privateMode = active
    if !active { startPocket() }
  }
  func installDriver() {
    // Local consent only. No launch, web URL or remote message calls this action.
    guard !testMode, popoverOpen, !installingMic, child == nil, !viewOnly else { return }
    refresh()
    guard !driver, !needsRestart else { return }
    installingMic = true
    installFailed = false
    Task { @MainActor in
      let result = await MicrophoneSetup.install()
      refresh()
      installingMic = false
      installFailed = result == .failed || (result == .installed && !driver && !needsRestart)
      if !popoverOpen && !driver && result != .cancelled { showSetup?() }
    }
  }
  func openPocketdive() {
    NSWorkspace.shared.open(pocketdiveSite)
  }
  func connectBrowser(_ url: URL) {
    guard let u = URLComponents(url: url, resolvingAgainstBaseURL: false),
      u.scheme == "pocketdive-voice", u.host == "connect", u.path == "/",
      u.user == nil, u.password == nil, u.port == nil, u.query == nil,
      let key = u.fragment, key.utf8.count == 64,
      key.allSatisfy({ $0.isASCII && $0.isHexDigit })
    else { return }
    if pocket && !connected { stop() }
    guard child == nil else {
      showMessage("Pocketdive is busy", "End your current session or switch off private sharing before connecting Pocketdive.")
      return
    }
    driver = Inputs.cable != nil
    guard driver || testMode else {
      showMessage("Finish voice setup", "Open Pocketdive in the menu bar and enable your phone microphone. You can still share your screens and phone camera.")
      return
    }
    notice = ""
    browser = true
    launch(["-panel", "-web-voice"] + (testMode ? ["-demo"] : []), key: key)
  }
  func showMessage(_ title: String, _ detail: String) {
    guard !testMode else { return }
    let a = NSAlert()
    a.messageText = title
    a.informativeText = detail
    a.addButton(withTitle: "OK")
    NSApp.activate(ignoringOtherApps: true)
    a.runModal()
  }
  func confirmBrowser(_ code: String) {
    guard browser, let p = child, code.count == 6,
      code.allSatisfy({ $0.isNumber && $0.isASCII }) else { return }
    if testMode {
      guard p.arguments == ["-panel", "-web-voice", "-demo"] else { stop(); return }
    } else {
      let alert = NSAlert()
      alert.messageText = "Connect phone voice to this Mac?"
      alert.informativeText = "Check that Pocketdive shows " + code.prefix(3) + " " + code.suffix(3) +
        ". When you unmute the phone, Pocketdive can use your phone as the Mac microphone and start Skydive. Other apps using that input may hear you. Mute to stop."
      alert.addButton(withTitle: "Cancel")
      alert.addButton(withTitle: "Allow this session")
      prompt = alert
      NSApp.activate(ignoringOtherApps: true)
      let allowed = alert.runModal() == .alertSecondButtonReturn
      prompt = nil
      guard child === p else { return }
      guard allowed else { stop(); return }
    }
    do { try input?.fileHandleForWriting.write(contentsOf: Data(("allow " + code + "\n").utf8)) }
    catch { stop() }
  }
  func route() {
    if testMode { return }
    if !voice { finishListening(); return }
    stopRequest = nil
    if automatic {
      if !Inputs.activate() { notice = "Couldn’t switch to the phone microphone. Check voice setup and try again." }
    } else {
      Inputs.restore()
    }
  }
  func feedback(_ line: String) {
    guard pocket, connected, !recovering, !viewOnly, !testMode, let input else { return }
    try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
  }
  private func finishListening() {
    guard !testMode else { return }
    listening.finish(force: stopRequest != nil || quitting) { [weak self] confirmed in
      guard let self, !voice else { return }
      // Do not expose the physical Mac mic to a listener that may still be on.
      if confirmed { Inputs.restore() }
      if let id = stopRequest {
        stopRequest = nil
        feedback((confirmed ? "stopped " : "unknown ") + id)
      }
    }
  }
  private var quitting = false, quitWaiting = false
  /// Quit stops phone audio at once, then waits for Skydive to confirm it is
  /// muted so the previous input can come back. If it never confirms, quit
  /// leaves the input on the phone cable rather than expose the Mac mic.
  /// Returns false when nothing needs waiting for.
  func quit(_ done: @escaping () -> Void) -> Bool {
    if quitWaiting { return true }
    // Force a verified stop, even for listening started with the hotkey.
    quitting = true
    stop()
    guard !testMode, listening.stopping else { return false }
    quitWaiting = true
    let deadline = Date().addingTimeInterval(5)
    func poll() {
      if !listening.stopping || Date() > deadline { done(); return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
    }
    poll()
    return true
  }
  /// A quit that could not confirm Skydive muted leaves the cable selected.
  /// Put the old input back on launch, but only while Skydive is not running.
  static func recoverInput() {
    guard UserDefaults.standard.string(forKey: Inputs.saved) != nil,
      NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty
    else { return }
    Inputs.restore()
  }
  func clearSession() {
    stopRequest = nil
    if let activeSession { ProcessInfo.processInfo.endActivity(activeSession) }
    activeSession = nil
    recovering = false
    preview.hide()
    cameraOn = false
    voice = false
    route()
    level = 0
    delay = ""
    connected = false
    peer = Host.current().localizedName ?? "This Mac"
    updateIcon?()
  }
  func copyLink() {
    guard let pocketLink else { return }
    let board = NSPasteboard.general
    board.clearContents()
    board.setString(pocketLink, forType: .string)
    // Keep it out of clipboard managers' history where they honor this marker.
    board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
    copiedChange = board.changeCount
    linkCopied = true
  }
  /// The link is a credential. Once it is used or replaced, take it back off
  /// the clipboard unless something else was copied since.
  private func forgetCopiedLink() {
    guard let copied = copiedChange else { return }
    copiedChange = nil
    linkCopied = false
    if NSPasteboard.general.changeCount == copied { NSPasteboard.general.clearContents() }
  }
  func stop() {
    if remote { remote = false; RemotePair.clear() }
    rotate?.cancel()
    rotate = nil
    idleStop?.cancel()
    idleStop = nil
    pairing = false
    verifyingPhone = false
    phoneDigits = ""
    submitted = false
    let graceful = pocket && connected
    pocket = false
    let p = child
    child = nil
    try? input?.fileHandleForWriting.close()
    input = nil
    if let p, p.isRunning {
      if graceful {
        // EOF cancels capture immediately. Let the helper send its final
        // control message and encrypted Close notice after capture stops.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
          if p.isRunning { p.terminate() }
        }
      } else { p.terminate() }
    }
    qr = nil
    running = false
    browser = false
    webReady = false
    if let prompt { NSApp.abortModal(); prompt.window.close() }
    clearSession()
  }
  func share(_ on: Bool) {
    notice = ""
    guard on else {
      stop()
      return
    }
    guard child == nil else { return }
    guard let ip = testMode ? "127.0.0.1" : privateAddress() else {
      notice = "Connect to a private network and try again."
      return
    }
    address = ip
    launch(testMode ? ["-panel", "-demo"] : ["-panel", "-ip", ip])
  }
  private func launch(_ arguments: [String], key: String? = nil) {
    let p = Process()
    let pipe = Pipe()
    let control = Pipe()
    p.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pocketdive-host")
    p.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    environment["POCKETDIVE_SITE"] = pocketdiveSite.absoluteString
    environment["POCKETDIVE_TURN_ACCESS"] = nil
    if arguments.contains("-pocket"), !testMode, let access = TurnAccess.access {
      environment["POCKETDIVE_TURN_ACCESS"] = access
    }
    p.environment = environment
    p.standardOutput = pipe
    p.standardInput = control
    p.standardError = FileHandle.nullDevice
    p.terminationHandler = { [weak self] task in
      Task { @MainActor in
        guard let self, self.child === task else { return }
        if self.pocket {
          let joined = self.connected
          if !joined && (self.submitted || self.verifyingPhone) {
            self.notice = "The code didn’t match or pairing expired. Scan a new code to try again."
          }
          self.stop()
          self.ended = true
          if !joined && self.notice.isEmpty { self.notice = "Couldn’t pair. Check your connection and try again." }
          return
        }
        let web = self.browser
        self.stop()
        if web { return }
        self.notice =
          "Couldn’t run the host. Stop any Terminal copy of Pocketdive and check Keychain access, then turn sharing on again."
      }
    }
    do {
      try p.run()
      child = p
      input = control
      if let key { try control.fileHandleForWriting.write(contentsOf: Data((key + "\n").utf8)) }
      let reader = pipe.fileHandleForReading
      Task.detached { [weak self] in
        var pending = Data()
        while !Task.isCancelled {
          let next = reader.availableData
          if next.isEmpty { break }
          pending.append(next)
          if pending.count > 1024 * 1024 { break }
          while let end = pending.firstIndex(of: 10) {
            let line = String(decoding: pending[..<end], as: UTF8.self)
            pending.removeSubrange(...end)
            guard let self, await self.take(line, from: p) else { return }
          }
        }
      }
    } catch { stop(); notice = "The host helper couldn’t start. Reinstall Pocketdive." }
  }
  private func take(_ line: String, from process: Process) -> Bool {
    guard child === process else { return false }
    event(line)
    return true
  }
  func event(_ line: String) {
    let parts = line.split(separator: " ", maxSplits: 1)
    guard parts.count == 2 else { return }
    let value = String(parts[1])
    switch parts[0] {
    case "pocket":
      guard pocket else { return }
      // A mismatched helper must never send the phone to a different website.
      guard value.hasPrefix(pocketdiveSite.absoluteString + "/#pocket="), let code = makeCode(value) else {
        stop()
        notice = "Couldn’t create a Pocketdive code. Reopen the app and try again."
        return
      }
      qr = code
      pocketLink = value
      linkCopied = false
      if remote { RemotePair.save(value) }
      rotate = Task { [weak self] in
        // A remote link travels to a phone that isn't here, so it lives close to
        // the signaling room's five-minute limit.
        try? await Task.sleep(for: .seconds(self?.remote == true ? 280 : 105))
        guard !Task.isCancelled, let self, self.pocket, !self.connected, !self.pairing else { return }
        // A closed menu gets a fresh code when it next opens.
        self.codeExpired()
      }
    case "verify":
      guard pocket, !connected, !submitted, !verifyingPhone, value == "phone"
      else { stop(); return }
      qr = nil
      pairing = true
      verifyingPhone = true
      if remote { RemotePair.clear() }
      // Bring the code field back if the menu was closed while the phone joined.
      if !attending { openPopover?() }
    case "recovering":
      guard pocket, connected else { return }
      recovering = value == "1"
      if recovering {
        stopRequest = nil
        preview.hide()
        cameraOn = false
        voice = false
        level = 0
        route()
        updateIcon?()
      }
    case "pairing":
      if pocket { pairing = true; qr = nil }
    case "photo":
      guard pocket, connected else { return }
      if value == "-" {
        preview.hide()
        cameraOn = false
      } else if let data = Data(base64Encoded: value), data.count <= 360 * 1024 {
        preview.show(data)
        if !cameraOn { cameraOn = true }
      }
    case "web": webReady = browser && value == "ready"
    case "confirm": confirmBrowser(value)
    case "ready":
      guard !browser else { return }
      qr = makeCode(value)
      running = true
      updateIcon?()
      if !testMode && !CGPreflightScreenCaptureAccess() {
        notice = "Allow Screen Recording in Settings to share the Mac’s display."
      }
    case "session":
      if value == "-" {
        if pocket { ended = true }
        clearSession()
      } else {
        if pocket {
          guard submitted, value == "pocket" else { stop(); return }
          connected = true
          qr = nil
          pairing = false
          rotate?.cancel()
          let owner = child
          closePopover?()
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard self.child === owner, self.pocket, self.connected else { return }
            do { try self.input?.fileHandleForWriting.write(contentsOf: Data("visible\n".utf8)) }
            catch { self.stop() }
          }
        }
        if !testMode && (pocket || browser) && activeSession == nil {
          activeSession = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled], reason: "Pocketdive phone session")
        }
        peer = browser || pocket ? "iPhone browser" : "iPhone · " + value
        connected = true
        updateIcon?()
      }
    case "voice":
      voice = value == "1"
      level = 0
      route()
      if voice && autoListen && !testMode { listening.start(remote: true) }
      updateIcon?()
    case "stop-listening":
      guard pocket, connected, !recovering, !viewOnly, !testMode, !voice, autoListen,
        let number = UInt32(value), number > 0, String(number) == value else { return }
      stopRequest = value
      finishListening()
    case "peak": level = min(18, Int(18 * sqrt(Double(value).map { $0 / 32768 } ?? 0)))
    case "delay": delay = value + " ms"
    case "error":
      switch value {
      case "pair": notice = "This connection expired or was interrupted. Try a fresh code."
      case "audio": notice = "Voice is unavailable. Finish microphone setup and restart your Mac."
      case "access": notice = "Allow Pocketdive in Accessibility, then retry."
      default: notice = "Allow Pocketdive in Screen Recording, then quit and reopen Pocketdive."
      }
    default: break
    }
  }
  func setLogin(_ enabled: Bool) {
    do {
      if enabled {
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      refresh()
      if SMAppService.mainApp.status == .requiresApproval {
        notice = "Approve Pocketdive in System Settings → Login Items."
      }
    } catch { notice = "Install Pocketdive in Applications to use Open at login." }
  }
  func cancelPermissionWait() {
    permissionWait?.cancel()
    permissionWait = nil
  }
  // The macOS prompts return before the user has chosen. Only re-open a
  // dismissed setup panel if the user is still granting access in Settings.
  func permissions(_ access: Bool, fromSetup: Bool = false) {
    guard !testMode else { return }
    cancelPermissionWait()
    if fromSetup && (access ? AXIsProcessTrusted() : CGPreflightScreenCaptureAccess()) {
      opened()
      return
    }
    if access {
      let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
      _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    } else {
      _ = CGRequestScreenCaptureAccess()
    }
    let key = access ? "Accessibility" : "ScreenCapture"
    NSWorkspace.shared.open(
      URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_" + key)!)
    DragHint.show(access ? "Accessibility" : "Screen & System Audio Recording") {
      access ? AXIsProcessTrusted() : CGPreflightScreenCaptureAccess()
    }
    guard fromSetup else { return }
    permissionWait = Task { @MainActor [weak self] in
      for _ in 0..<120 {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled, let self, child == nil, !privateMode, !installingMic else { return }
        guard access ? AXIsProcessTrusted() : CGPreflightScreenCaptureAccess() else { continue }
        if popoverOpen {
          opened()
        } else if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" {
          showSetup?()
        }
        return
      }
    }
  }
  func checkSetup() {
    guard !testMode, popoverOpen, child == nil, !installingMic, !privateMode, permissionWait == nil else { return }
    if !skydiveOK && !viewOnly {
      if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.sky.dive").isEmpty { opened() }
    } else if !screenOK {
      if CGPreflightScreenCaptureAccess() { opened() }
    } else if driver && !accessOK && autoListen && AXIsProcessTrusted() { opened() }
  }
  func shortcut(_ voice: Bool) {
    guard AXIsProcessTrusted() else {
      notice = "Allow Accessibility in Settings to send shortcuts."
      return
    }
    if voice {
      listening.toggle()
      return
    }
    NSApp.hide(nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
      for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: 49, keyDown: down)
        e?.flags = .maskControl
        e?.post(tap: .cghidEventTap)
      }
    }
  }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
  let model = Model(), pop = NSPopover()
  var item: NSStatusItem!
  /// The menu, popped out while a phone pairs. See popoverDidClose.
  private(set) var pairWindow: NSWindow?
  private weak var menuWindow: NSWindow?
  private var menuAnchor = CGRect.zero
  private var menuArea = CGRect.zero
  private var fitting = false
  func applicationDidFinishLaunching(_ n: Notification) {
    model.testMode = CommandLine.arguments.contains("--self-test")
    if model.testMode {
      model.share(true)
      DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        let m = self.model
        let ready = m.running && m.qr != nil && m.driver == (Inputs.cable != nil)
        m.event("session 127.0.0.1")
        m.event("delay 23")
        m.event("voice 1")
        m.event("peak 16384")
        let meter = m.connected && m.voice && m.level > 0 && m.delay == "23 ms"
        m.event("session -")
        let brand = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        let art = Bundle.main.url(forResource: "sky", withExtension: "webp").flatMap { NSImage(contentsOf: $0) }
        let ok = MicrophoneSetup.validBundle && ready && meter && !m.connected && !m.voice && m.level == 0 && m.delay.isEmpty
          && brand == "Pocketdive" && art?.isValid == true
        print("BlackHole detected:", m.driver)
        self.model.stop()
        guard m.testSetup() else { print("FAIL: menu setup"); exit(1) }
        print("PASS: simulated stop confirmation, permission change and menu layout")
        print(ok ? "PASS: helper, pipe, QR, artwork, microphone license and no bundled installer" : "FAIL")
        guard ok else { exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) {
          print("FAIL: browser voice timeout")
          exit(1)
        }
        Task { @MainActor in
          do {
            try await m.testVoice()
            print("PASS: synthetic browser authentication, voice meter, mute and disconnect")
            exit(0)
          } catch {
            print("FAIL: synthetic browser voice")
            exit(1)
          }
        }
      }
      return
    }
    model.listening.ready = { [weak self] in
      if let self, self.model.voice { self.model.feedback("listening") }
    }
    model.listening.report = { [weak self] text in self?.model.notice = text }
    if !model.listening.register() {
      model.notice = "Control–Option–Space is in use by another app."
    }
    Model.recoverInput()
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.target = self
    item.button?.action = #selector(toggle)
    model.updateIcon = { [weak self] in self?.icon() }
    icon()
    pop.delegate = self
    model.closePopover = { [weak self] in
      self?.pop.performClose(nil)
      self?.pairWindow?.close()
    }
    model.openPopover = { [weak self] in self?.showMenu() }
    model.showSetup = { [weak self] in self?.showMenu() }
    pop.behavior = .transient
    pop.animates = false
    pop.contentViewController = NSHostingController(rootView: Panel(m: model))
    let center = NSWorkspace.shared.notificationCenter
    for event in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
      center.addObserver(self, selector: #selector(stopBrowser), name: event, object: nil)
    }
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(stopBrowser), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    RemotePair.listen(model)

    // Open at login never starts an unattended private listener.
    if !model.browser {
      // The status button may not have a screen until the next AppKit pass.
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.pop.isShown, self.model.child == nil else { return }
        self.toggle()
      }
    }
  }
  func popoverDidClose(_ notification: Notification) {
    if let window = menuWindow {
      NotificationCenter.default.removeObserver(self, name: NSWindow.didResizeNotification, object: window)
      NotificationCenter.default.removeObserver(self, name: NSWindow.didMoveNotification, object: window)
    }
    menuWindow = nil
    if model.shouldPopOut && !model.testMode {
      popOut()
    } else {
      model.dismissed()
    }
  }
  /// Keeps pairing alive after the menu closes: same panel, in a small window
  /// that stays on top until the phone connects or the person closes it.
  func popOut() {
    if let pairWindow {
      pairWindow.makeKeyAndOrderFront(nil)
      return
    }
    let host = NSHostingController(rootView: Panel(m: model))
    host.sizingOptions = [.preferredContentSize]
    let window = NSWindow(contentViewController: host)
    window.title = "Pair your iPhone"
    window.styleMask = [.titled, .closable]
    window.isReleasedWhenClosed = false
    window.level = .floating
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    window.delegate = self
    if !menuAnchor.isEmpty {
      let size = window.frame.size
      let x = min(max(menuAnchor.midX - size.width / 2, menuArea.minX + 8), menuArea.maxX - size.width - 8)
      window.setFrameTopLeftPoint(NSPoint(x: x, y: menuArea.maxY - 8))
    } else {
      window.center()
    }
    pairWindow = window
    model.poppedOut = true
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
  }
  func windowWillClose(_ notification: Notification) {
    guard let window = notification.object as? NSWindow, window === pairWindow else { return }
    pairWindow = nil
    // Closing the pairing window cancels pairing.
    model.pairWindowClosed()
  }
  /// The menu, or the popped-out window when one is up.
  func showMenu() {
    if let pairWindow {
      NSApp.activate()
      pairWindow.makeKeyAndOrderFront(nil)
    } else if !pop.isShown {
      toggle()
    }
  }
  func popoverDidShow(_ notification: Notification) {
    guard let window = pop.contentViewController?.view.window else { return }
    menuWindow = window
    // Keep this transient menu under its button and above the floating
    // Skydive launcher. Its transparent window margins do not affect layout.
    window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 4)
    for event in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(fitMenu), name: event, object: window)
    }
    fitMenu()
  }
  @objc private func fitMenu() {
    guard !fitting, let window = menuWindow, !menuArea.isEmpty else { return }
    fitting = true
    defer { fitting = false }
    let target = MenuPlacement.frame(size: window.frame.size, anchor: menuAnchor, visible: menuArea)
    if window.frame != target { window.setFrame(target, display: true) }
  }
  @objc func stopBrowser() {
    model.cancelPermissionWait()
    if model.child != nil { model.stop() }
    pop.performClose(nil)
    pairWindow?.close()
  }
  func application(_ app: NSApplication, open urls: [URL]) {
    if let url = urls.first, !CommandLine.arguments.contains("--self-test") {
      model.connectBrowser(url)
    }
  }
  func icon() {
    let badge = model.voice ? "mic.fill" : model.connected ? "iphone.gen3" : model.running ? "display" : nil
    item.button?.image = MenuMark.image(status: badge)
    item.button?.toolTip = "Pocketdive · " + model.status
  }
  @objc func toggle() {
    if pairWindow != nil {
      showMenu()
      return
    }
    if pop.isShown {
      pop.performClose(nil)
      return
    }
    guard let b = item.button, let window = b.window, let screen = window.screen ?? NSScreen.main else { return }
    menuAnchor = window.convertToScreen(b.convert(b.bounds, to: nil))
    menuArea = screen.visibleFrame
    model.menuHeight = min(650, max(120, menuArea.height - 60))
    model.opened()
    pop.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    pop.contentViewController?.view.window?.makeKey()
  }
  func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMenu()
    return true
  }
  func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
    model.quit { NSApp.reply(toApplicationShouldTerminate: true) } ? .terminateLater : .terminateNow
  }
  func applicationWillTerminate(_ n: Notification) { model.stop() }
}
@main struct Main {
  @MainActor static func main() {
    if CommandLine.arguments.contains("--turn-id") {
      print(TurnAccess.enrollmentID())
      return
    }
    if RemotePair.command(CommandLine.arguments) { return }
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
  }
}
