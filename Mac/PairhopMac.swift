// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import ApplicationServices
import CoreImage
import Darwin
import ServiceManagement
import SwiftUI
import os

/// The pairing site. A fork that runs its own copy of Web/ sets PocketdiveSite
/// in Info.plist. Anything but a bare https origin falls back to pocketdive.ai.
let pairhopSite = configuredSite(Bundle.main.object(forInfoDictionaryKey: "PocketdiveSite") as? String)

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
  /// The six digits the helper minted for this pairing. Shown on the Mac only.
  /// Never traced, logged, copied or put in a link.
  @Published var pairCode: String?
  /// New phones enter the code on their own side (`verify entry`).
  @Published var codeEntry = false
  var pairCodeText: String { PairCode.display(pairCode ?? "") }
  var showsPairCode: Bool { pocket && !connected && !verifyingPhone && pairCode != nil }
  /// The legacy field (old phones show the code, the person types it here).
  var phoneField: String {
    get { PairCode.field(phoneDigits) }
    set { phoneDigits = PairCode.digits(newValue) }
  }
  func submitPhoneField() { if canApprove { approvePhone() } }
  @Published var recovering = false
  private var activeSession: NSObjectProtocol?
  @Published var privateMode = false
  @Published var shareSecondDisplay = false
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
  /// Brings the app forward and puts the cursor in the six-digit field.
  var focusVerification: (() -> Void)?
  /// Bumped when the field should take focus. The panel watches it.
  @Published var codeFocus = 0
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
    trace("pair window closed")
    poppedOut = false
    if pocket && !connected { stop("window-closed") }
    dismissed()
  }
  /// A shown code ran out. An open menu gets a new one; a popped-out window
  /// stops instead of minting codes forever on every Space.
  func codeExpired() {
    trace("code expired attending=\(attending)")
    if attending && !poppedOut && localCodeAllowed { startPocket() } else {
      let wasOut = poppedOut
      stop("code-expired")
      if wasOut { closePopover?() }
      startTrustedListener()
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
  @Published var autoListen = true {
    didSet {
      defaults.set(autoListen, forKey: "autoListen")
      if !autoListen { finishListening() } else if voice { startSkydiveForVoice() }
    }
  }
  @Published var voice = false
  @Published var level = 0
  @Published var delay = ""
  @Published var address = privateAddress() ?? "No private network"
  @Published var peer = Host.current().localizedName ?? "This Mac"
  private var privatePeerAddress: String?
  @Published private(set) var pairhopConsent: PairhopPermission?
  @Published private(set) var pairhopControlActive = false
  @Published private(set) var pairhopRememberedDevices: Set<String>
  @Published private var pairhopVerifiedDevice: String?
  @Published private(set) var rememberPairhopDevice = false
  private static let pairhopRememberedDevicesKey = "pairhop.control.rememberedDevices"
  private var pairhopRequiresManualControl = false
  private var pairhopSession: UInt64?
  private var pairhopLastSession: UInt64 = 0
  private var pairhopSkydiveStatus: Listening.RemoteStatus = .idle
  private var pairhopStatusTask: Task<Void, Never>?
  var pairhopStatusInterval: Duration = .seconds(1)
  private var pairhopSharedDisplay: CGDirectDisplayID?
  private var pairhopVirtualDisplay: PairhopVirtualDisplay?
  // The self-test checks pointer dispatch without posting any desktop events.
  var testPairhopPointer: ((PairhopPointer) -> Void)?
  private var privateXrClient: String?
  var glassesMode: GlassesStatus.Mode? {
    guard running, connected, !browser, !pocket, !trustedListening,
      privatePeerAddress != nil, let privateXrClient else { return nil }
    return GlassesStatus.Mode(rawValue: privateXrClient)
  }
  var auraActive: Bool { glassesMode == .aura }
  @Published var notice = ""
  @Published var micRecoveryNotice: String?
  @Published var driver = Inputs.cable != nil
  @Published var login = SMAppService.mainApp.status == .enabled
  @Published var qr: NSImage? {
    didSet {
      if qr == nil {
        pocketLink = nil
        forgetCopiedLink()
        privateInvitation = nil
        showsPrivateQR = false
        clearCopiedPrivateInvitation()
      }
    }
  }
  /// The link behind the QR, for Copy link (Jump Desktop and other remote
  /// sessions sync the clipboard to the phone).
  private(set) var pocketLink: String?
  @Published var linkCopied = false
  private var copiedChange: Int?
  private var privateInvitation: String?
  @Published private(set) var showsPrivateQR = false
  @Published private(set) var privateInvitationCopied = false
  private var privatePasteboard: (board: NSPasteboard, changeCount: Int)?
  private var privatePasteboardExpiry: Task<Void, Never>?
  @Published var automatic = true {
    didSet {
      defaults.set(automatic, forKey: "automatic")
      route()
    }
  }
  var status: String {
    if recovering { return "Waiting for iPhone" }
    if pocket { return connected ? "iPhone connected" : "Pair iPhone" }
    if trustedListening { return connected ? "iPhone connected" : "Ready for your iPhone" }
    if browser { return connected ? "Browser connected" : "Connecting" }
    if glassesMode == .meta { return GlassesStatus.Mode.meta.title }
    return running ? (connected ? "Connected" : "Sharing") : "Off"
  }
  var child: Process?
  var input: Pipe?
  var updateIcon: (() -> Void)?
  var testMode = false
  @Published private(set) var handoffRequest: DeviceHandoff?
  @Published private(set) var handoffDestination: DeviceHandoff.Destination?
  @Published private(set) var handoffInProgress = false
  private var retiringHandoffHelper: Process?
  private var handoffWatch: Task<Void, Never>?
  var testHandoffHelperRunning: ((Process) -> Bool)?

  // Trusted iPhone. See Trust.swift. T lives in the Keychain (KeychainTrustStore
  // caches the value it read) and is handed to a helper only on its stdin; it is
  // never logged or shown.
  var trustStore: TrustStore = KeychainTrustStore()
  /// The headless -trusted helper is running, from launch until it stops.
  /// It stays true during a trusted session.
  @Published var trustedListening = false
  /// The T for the QR helper that is pairing now. Saved only after the digits were approved.
  var candidateTrust: String?
  /// The screen is locked, the session is switched away or the Mac sleeps.
  var screenLocked = false
  /// Replaces the real helper launch. It must set `child` and `input`. Tests use it.
  var launcher: (@MainActor ([String]) -> Void)?
  /// Asks the system, live, whether the screen is locked. Tests replace it.
  var lockProbe: (() -> Bool)?
  /// The flag from notifications or the live check, whichever says locked.
  var isLockedNow: Bool {
    screenLocked || (lockProbe ?? (testMode ? { false } : Model.systemSessionLocked))()
  }
  static func systemSessionLocked() -> Bool { locked(from: CGSessionCopyCurrentDictionary() as? [String: Any]) }
  /// No session dictionary at all (login window, no console session) counts as locked.
  /// A dictionary without the lock key means unlocked.
  static func locked(from session: [String: Any]?) -> Bool {
    guard let session else { return true }
    return session["CGSSessionScreenIsLocked"] as? Bool ?? false
  }
  @Published var trustRevision = 0
  /// The trusted helper that just exited. A `trust revoked` it printed first may still be in the pipe.
  private weak var exitedTrusted: Process?
  /// This code-paired helper's phone confirmed it stored T. The helper now also
  /// watches the T mailbox, so its `trust revoked` and `trust seen` count.
  private var pairedHoldsTrust = false
  /// A phone really joined this code pairing (set at `session pocket`, cleared by stop()).
  private var pocketJoined = false
  /// How many delayed relaunches were scheduled. Tests watch it.
  private(set) var trustedRestarts = 0
  /// Digest of the last wake the helper accepted. Memory only. Handed back after a relaunch.
  private var lastSeen: String?
  private var trustedForcedViewOnly = false
  private var trustedLaunchedAt = Date.distantPast
  private var trustedQuickExits = 0
  private var trustedRetry: Task<Void, Never>?
  var hasTrustedIPhone: Bool {
    // A self-test never reads the real Keychain, whatever store it forgot to replace.
    if testMode && trustStore is KeychainTrustStore { return false }
    return trustStore.load() != nil
  }

  // MARK: Paired card

  static let phoneNameKey = "trustedPhoneName"
  /// "Paired" means a trusted iPhone is stored and no Forget is waiting on a failed delete.
  var paired: Bool { hasTrustedIPhone && !forgetPending }
  /// Every local route to a pairing code (menu open, New code, continue without voice, private
  /// sharing off, a code running out) asks this. Remote pairing stands apart and keeps working.
  var localCodeAllowed: Bool { !paired || remote }
  /// Idle and paired: the menu shows the paired card (never a code or "Session closed").
  var showsPairedCard: Bool { paired && !remote && !pocket && !verifyingPhone && !voiceSetup && screenOK }
  /// Idle and paired, but Screen Recording is missing: the screen step shows, never "Ready".
  var pairedNeedsScreen: Bool { paired && !remote && !pocket && !verifyingPhone && !voiceSetup && !screenOK }
  /// Idle and paired: the voice steps may take the menu (nothing live, no code, no browser).
  var canBeginVoiceSetup: Bool { !handoffInProgress && paired && !remote && !connected && !browser && !running && !privateMode && !pocket }
  /// Watches the voice steps while the menu is open: once voice is ready the card and listener return.
  func voiceSetupProgress() {
    guard voiceSetup, popoverOpen, !installingMic else { return }
    if !testMode { refresh() }
    if screenOK && voiceReady { opened() }
  }
  /// Decline on the code check. A paired Mac goes back to listening, not to "Getting ready…".
  func declinePhone() {
    stop()
    ended = true
    startTrustedListener()
  }
  /// Disconnect voice on a browser session.
  func disconnectBrowser() {
    stop()
    ended = true
    startTrustedListener()
  }
  /// Which main screen the menu shows when no settings page is open. The panel draws exactly this.
  enum MainScreen: Equatable {
    case privateViewer, live, pairedNeedsScreen, pairedCard, sessionClosed, verification, pairing, setup
  }
  var mainScreen: MainScreen {
    if running || privateMode { return .privateViewer }
    if browser || connected { return .live }
    if pairedNeedsScreen { return .pairedNeedsScreen }
    if showsPairedCard { return .pairedCard }
    if ended && !paired { return .sessionClosed }
    if verifyingPhone { return .verification }
    if pocket { return .pairing }
    return .setup
  }
  var microphoneStatusLabel: String {
    let device = mainScreen == .privateViewer ? (auraActive ? "XR" : "Device") : "iPhone"
    return "\(device) mic \(voice ? "live" : "off")"
  }
  static let pairedHeading = "Paired iPhone"
  static let pairedReadyLine = "Ready. Tap Start session on your iPhone."
  static let pairedStartingLine = "Getting ready…"
  /// "Ready" only while the listener is really running.
  var pairedStatusLine: String { listenerReady ? Model.pairedReadyLine : Model.pairedStartingLine }
  /// What the paired card says besides its status: a mic notice, a restore failure, a Keychain
  /// failure. Never a "scan a new code" line: nothing is being scanned while paired.
  var pairedNotice: String { VerifyFailure.isFailureNotice(notice) ? "" : notice }
  /// The paired menu is showing the voice steps (the listener is stopped meanwhile).
  @Published var voiceSetup = false
  /// The idle trusted listener is really running and nothing is connecting to it.
  var listenerReady: Bool { trustedListening && child != nil && !connected && !recovering }
  /// Skydive, the microphone driver and (when syncing) Accessibility are all in place.
  var voiceReady: Bool { skydiveOK && driver && (!autoListen || accessOK) }
  /// The phone's name from the join in flight. Kept only once that phone is the trusted one.
  private var pendingPhoneName: String?
  var pairedName: String { _ = trustRevision; return DeviceName.shown(defaults.string(forKey: Self.phoneNameKey)) }
  private func saveName(_ name: String) {
    guard defaults.string(forKey: Self.phoneNameKey) != name else { return }
    defaults.set(name, forKey: Self.phoneNameKey)
    trustRevision += 1
  }
  private func clearName() {
    pendingPhoneName = nil
    guard defaults.object(forKey: Self.phoneNameKey) != nil else { return }
    defaults.removeObject(forKey: Self.phoneNameKey)
    trustRevision += 1
  }
  /// The helper reported the joining phone's name. Display only.
  private func phoneNamed(_ value: String) {
    guard let name = DeviceName.decode(value) else { return }
    if trustedListening {
      // A trusted helper only ever hears from the phone that holds T.
      if connected { saveName(name) } else { pendingPhoneName = name }
    } else if pocket {
      if pairedHoldsTrust { saveName(name) } else { pendingPhoneName = name }
    }
  }
  /// New code, while paired, goes back to listening instead.
  func newCode() {
    if localCodeAllowed { startPocket() } else { startTrustedListener() }
  }
  /// Forget from a main screen. With the menu open the next step is a code.
  func forgetFromMenu() {
    forgetTrustedIPhone()
    voiceSetup = false
    if popoverOpen { ended = false; startPocket() }
  }
  /// The paired menu's way to the voice steps: the listener steps aside until they are done.
  func beginVoiceSetup() {
    guard paired, !remote else { viewOnly = false; opened(); return }
    // Never during a live session or a pairing: the steps would sit under it, stale.
    guard canBeginVoiceSetup else { return }
    releaseIdleListener()
    viewOnly = false
    ended = false
    voiceSetup = true
  }

  // Follow-ups: test seams and state. See the header of SetupTest's followups block.
  /// Seals close=forgot into the T mailbox with the T captured before the delete
  /// (T is already gone from the Keychain when this runs). Tests replace it.
  var forgetSealer: (@MainActor (String) async -> Bool)?
  /// Replaces the real display list. Tests use it.
  var displayProvider: (() -> [UInt32])?
  var displayDebounce: TimeInterval = 1.0
  /// Replaces `Inputs.cable != nil` when a browser voice link arrives.
  var driverProbe: (() -> Bool)?
  /// Replaces MicrophoneSetup.install().
  var installer: (@MainActor () async -> MicrophoneSetup.Result)?
  /// Every trace line goes here instead of os.Logger when set.
  var traceSink: ((String) -> Void)?
  private var launchedDisplays: [UInt32] = []
  private var displayTask: Task<Void, Never>?
  /// Where `forgetPending` is kept. Tests pass their own suite.
  let defaults: UserDefaults
  static let forgetPendingKey = "forgetPending"
  /// A Keychain delete failed. T is still stored, but the person (or the phone)
  /// forgot it: no listener may start with it. Kept in UserDefaults so a quit
  /// and relaunch does not forget it. Cleared only by a delete that worked, or
  /// by a new T replacing it. A launch retries the delete (`resumePendingForget`).
  private(set) var forgetPending: Bool {
    didSet { defaults.set(forgetPending, forKey: Self.forgetPendingKey) }
  }
  /// A wake was accepted (`trust seen`) and the handshake may still be under
  /// way. Until then or until the trusted window (40 s on the phone, plus
  /// slack) has passed, the listener is not idle and is never restarted.
  private var trustedBusyUntil = Date.distantPast
  static let trustedBusyWindow: TimeInterval = 45
  /// The trusted listener is up and nothing is connecting to it.
  var trustedIdle: Bool { trustedListening && !connected && Date() >= trustedBusyUntil }
  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    pairhopRememberedDevices = Set((defaults.stringArray(forKey: Self.pairhopRememberedDevicesKey) ?? [])
      .filter(Self.validDigest))
    forgetPending = defaults.bool(forKey: Self.forgetPendingKey)
    // Assigned here, not in the declarations: the observers above write to `defaults`.
    autoListen = defaults.object(forKey: "autoListen") as? Bool ?? true
    automatic = defaults.object(forKey: "automatic") as? Bool ?? true
    listening.remoteStatusChanged = { [weak self] in self?.updatePrivateSkydiveStatus() }
  }
  /// How many empty-display looks the wait makes before it gives up. A later
  /// display change starts it again.
  var displayRetryCap = 600
  /// Why the helper's six-digit check failed, from `verify failed <reason>`. Per attempt.
  private var verifyFailure: VerifyFailure?
  /// The code-pairing helper that just exited without a phone, and whether its
  /// reason line may still be in the pipe.
  private weak var exitedPocket: Process?

  /// A key trace line: notice level, so it persists and `log show` prints it.
  func trace(_ line: String) {
    if let traceSink { traceSink(line) } else { PairingTrace.logger.notice("\(line, privacy: .public)") }
  }
  /// A chatty trace line: info level (shown with `log show --info`, not kept).
  func traceInfo(_ line: String) {
    if let traceSink { traceSink(line) } else { PairingTrace.logger.info("\(line, privacy: .public)") }
  }
  func helperStderr(_ line: String) {
    guard let text = PairingTrace.helperLine(line) else { return }
    trace(text)
  }
  /// Everything except permissions: nothing else runs and nobody is mid-pairing.
  var shouldListenTrusted: Bool {
    child == nil && !trustedListening && !pocket && !browser && !running && !connected && !privateMode
      && !remote && !screenLocked && !installingMic && !quitting && !forgetPending && qr == nil && !voiceSetup
      && !handoffInProgress && hasTrustedIPhone
  }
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
    trace("menu opened")
    popoverOpen = true
    idleStop?.cancel()
    idleStop = nil
    cancelPermissionWait()
    if !testMode { refresh() }
    if privateMode || handoffInProgress { return }
    if skydiveOK && driver && (accessOK || !autoListen) { viewOnly = false }
    // A paired iPhone is waiting for Start session: the idle listener stays, and no code is made.
    if paired && !remote {
      ended = false
      if VerifyFailure.isFailureNotice(notice) { notice = "" }
      if voiceSetup && !readyForQR { return }
      voiceSetup = false
      if child == nil && !trustedListening { startTrustedListener() } else { recheckTrustedMode() }
      return
    }
    // An idle trusted listener makes way for a pairing code. A connected one stays.
    if child == nil || (trustedListening && !connected) {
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
    trace("approval submitted")
    phoneDigits = ""
    submitted = true
    verifyingPhone = false
    do { try input.fileHandleForWriting.write(contentsOf: answer) }
    catch { stop("write-failed") }
  }
  func dismissed() {
    trace("menu closed")
    popoverOpen = false
    phoneDigits = ""
    voiceSetup = false
    showsPrivateQR = false
    handoffRequest = nil
    if handoffInProgress { return }
    if privateMode && child == nil {
      privateSharing(false)
      return
    }
    guard pocket && !connected else {
      startTrustedListener()
      return
    }
    idleStop?.cancel()
    let owner = child
    idleStop = Task { [weak self] in
      try? await Task.sleep(for: .seconds(150))
      guard !Task.isCancelled, let self, !self.attending, self.child === owner,
        self.pocket, !self.connected
      else { return }
      self.stop("menu-closed-idle")
      self.startTrustedListener()
    }
  }
  func continueWithoutVoice() {
    guard child == nil, !installingMic else { return }
    if paired && !remote {
      // The listener picks the screen alone by itself, and returns to full mode when voice is ready.
      voiceSetup = false
      startTrustedListener()
      return
    }
    viewOnly = true
    if screenOK { startPocket() }
  }
  func startPocket() {
    guard !handoffInProgress, attending, !privateMode, !running, !browser, !connected, !installingMic else { return }
    let keepRemote = remote
    // A pairing code needs the helper slot. An idle trusted listener goes first.
    if pocket || (trustedListening && !connected) { stop(pocket ? "code-rotated" : "pairing-start") }
    remote = keepRemote
    guard readyForQR, child == nil else {
      remote = false
      // Nothing started, so nothing may be left without a listener. With the
      // menu open the setup screen is showing: leave the fallback out of it.
      if !popoverOpen { startTrustedListener() }
      return
    }
    cancelPermissionWait()
    notice = forgetPending ? forgetFailedNotice : ""
    ended = false
    pocket = true
    verifyFailure = nil
    pairCode = nil
    codeEntry = false
    // A code pairing never waits for a display: fall back to the main one.
    var shown = displayList()
    if shown.isEmpty { shown = [CGMainDisplayID()] }
    launchedDisplays = shown
    let flags = ["-panel", "-pocket", "-displays", shown.map { String($0) }.joined(separator: ",")]
    let sync = autoListen && !viewOnly ? ["-sync-voice"] : []
    // A fresh candidate T goes to the helper on stdin. It becomes the trusted
    // key only if this pairing reaches `session pocket` after the digits.
    let candidate = Model.makeTrustKey()
    candidateTrust = candidate.isEmpty ? nil : candidate
    launch(flags + (testMode ? ["-demo"] : []) + (viewOnly ? ["-no-voice"] : []) + sync)
    if child != nil, let candidate = candidateTrust { send(Model.trustLine(candidate)) }
  }
  /// All active displays, main display first. Never accept an arbitrary
  /// Core Graphics display ID from the network.
  private func displayList() -> [UInt32] {
    let all = (displayProvider ?? currentDisplayIDs)()
    offeredDisplays = all.count
    return all
  }
  /// One line to the helper's stdin. A broken pipe stops it.
  @discardableResult private func send(_ data: Data) -> Bool {
    guard let input else { return false }
    do { try input.fileHandleForWriting.write(contentsOf: data); return true }
    catch { stop("write-failed"); return false }
  }

  // MARK: Trusted iPhone

  func trustedArguments(displays: [UInt32]) -> [String] {
    ["-panel", "-pocket", "-trusted", "-displays", displays.map { String($0) }.joined(separator: ",")]
      + (testMode ? ["-demo"] : []) + (viewOnly ? ["-no-voice"] : [])
      + (autoListen && !viewOnly ? ["-sync-voice"] : [])
  }
  /// Starts the headless helper that waits for the paired iPhone. Safe to call
  /// from anywhere: it does nothing unless nothing else is running.
  func startTrustedListener() {
    if testMode && launcher == nil { return }
    guard shouldListenTrusted, let trust = trustStore.load() else { return }
    // The notification flag can lag: ask the system too, and fail closed.
    guard !isLockedNow else { return }
    if !testMode { refresh() }
    guard screenOK else { return }
    // Docked with the lid closed, or between monitors: never launch with no
    // display. Wait and look again.
    let displays = displayList()
    guard !displays.isEmpty else {
      traceInfo("no displays, waiting")
      scheduleDisplayCheck()
      return
    }
    // Nobody is at the Mac to finish voice setup: fall back to the screen alone.
    if !readyForQR {
      viewOnly = true
      trustedForcedViewOnly = true
    }
    trustedRetry?.cancel()
    trustedRetry = nil
    displayTask?.cancel()
    displayTask = nil
    trustedLaunchedAt = Date()
    launchedDisplays = displays
    launch(trustedArguments(displays: displays))
    guard child != nil, input != nil else { return }
    trustedListening = true
    // A failed write stops the helper. Without a retry nothing would listen.
    guard send(Model.trustLine(trust)) else { scheduleTrustedRestart(); return }
    if let seen = lastSeen, !send(Data(("seen " + seen + "\n").utf8)) { scheduleTrustedRestart() }
  }
  /// Forget this iPhone. Any helper that holds or may hold T goes first (the
  /// listener, a trusted session, a code-paired session whose phone may still
  /// resume with T). Then T is deleted at once, before anything slow: a quit or
  /// crash during the notice cannot bring it back, and a new pairing that
  /// finishes meanwhile is never touched, because nothing is deleted afterwards.
  /// Last, the phone is told, best effort, with the T captured here. The notice
  /// is sent even when the delete failed (the person did forget it); a delete
  /// that fails keeps the row, says so and blocks every listener start.
  func forgetTrustedIPhone() {
    trace("forget requested")
    let trust = trustStore.load()
    if trustedListening || pocket { stop("forget") }
    candidateTrust = nil
    finishForget()
    guard let trust, let sealer = forgetSealer ?? (testMode ? nil : sealForgetWithHelper) else { return }
    Task { @MainActor [weak self] in
      let sealed = await sealer(trust)
      self?.trace("forget notice sealed=\(sealed)")
    }
  }
  /// A forget that failed to delete is retried at launch.
  func resumePendingForget() {
    guard forgetPending else { return }
    trace("forget pending at launch")
    finishForget()
  }
  /// Deletes T. Only a delete that worked clears the row and the notice.
  private func finishForget() {
    trustedRetry?.cancel()
    trustedRetry = nil
    guard trustStore.clear() else {
      trace("forget delete failed")
      forgetPending = true
      notice = forgetFailedNotice
      trustRevision += 1
      return
    }
    forgetPending = false
    lastSeen = nil
    clearName()
    if notice == forgetFailedNotice { notice = "" }
    trustRevision += 1
  }

  // MARK: Display changes and mode re-checks

  /// The screens changed (a monitor came or went, a dock, the lid). An idle
  /// listener restarts with the current list, after a short pause so a burst
  /// of notifications is one restart. A connected session is left alone.
  func displaysChanged() {
    trace("displays changed")
    // An idle listener is checked against the new list. With no listener and
    // nothing else running, start one: an earlier wait may have given up.
    if trustedListening, !connected {
      scheduleDisplayCheck()
    } else if shouldListenTrusted {
      scheduleDisplayCheck()
    }
  }
  private func scheduleDisplayCheck() {
    displayTask?.cancel()
    let pause = displayDebounce
    displayTask = Task { @MainActor [weak self] in
      var tries = 0
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(pause))
        guard !Task.isCancelled, let self else { return }
        // Nothing listening to fix: a listener that is not there yet is started
        // below, one that is connected or gone is not touched.
        if self.trustedListening {
          if self.connected { return }
          // A wake was accepted and the phone is still connecting: wait it out.
          if !self.trustedIdle { continue }
          let now = self.displayList()
          // None right now: keep the listener we have and look again.
          if now.isEmpty {
            tries += 1
            if tries > self.displayRetryCap { self.trace("display wait gave up"); return }
            continue
          }
          if now == self.launchedDisplays { return }
          self.stop("display-change")
          self.startTrustedListener()
          return
        }
        guard self.shouldListenTrusted else { return }
        let now = self.displayList()
        if now.isEmpty {
          tries += 1
          if tries > self.displayRetryCap { self.trace("display wait gave up"); return }
          continue
        }
        self.displayTask = nil
        self.startTrustedListener()
        return
      }
    }
  }
  /// An idle listener that fell back to view only because voice was not set up
  /// goes back to full mode once voice is ready. Never touches a connected
  /// session or a view-only choice the person made.
  func recheckTrustedMode() {
    guard trustedIdle, trustedForcedViewOnly else { return }
    if !testMode { refresh() }
    guard screenOK, skydiveOK, driver, !autoListen || accessOK else { return }
    trace("voice is ready, restarting the listener in full mode")
    stop("mode-change")
    startTrustedListener()
  }
  /// An idle listener makes way for a pairing flow that runs its own checks (remote pairing).
  func releaseIdleListener() {
    if trustedListening && !connected { stop("release-idle") }
  }
  /// End session: only the session ends. The listener comes back.
  func endSession() {
    stop("user-end")
    ended = true
    startTrustedListener()
  }
  func screenDidLock(_ reason: String = "lock") {
    trace("screen \(reason)")
    screenLocked = true
    handoffRequest = nil
    handoffDestination = nil
    if handoffInProgress { privateMode = false }
    if child != nil { stop(reason) }
    if privateMode && paired { privateSharing(false) }
  }
  func screenDidUnlock() {
    trace("screen unlock or wake")
    screenLocked = false
    startTrustedListener()
  }
  /// A helper that dies at once, again and again, is not relaunched in a tight loop.
  func scheduleTrustedRestart() {
    trustedQuickExits += 1
    trustedRestarts += 1
    let wait = min(300, 5 << min(trustedQuickExits, 6))
    trustedRetry?.cancel()
    trustedRetry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(wait))
      guard !Task.isCancelled, let self else { return }
      self.startTrustedListener()
    }
  }
  func helperExited(_ task: Process) {
    guard child === task else { return }
    trace("helper exited")
    if trustedListening {
      exitedTrusted = task
      let quick = Date().timeIntervalSince(trustedLaunchedAt) < 5
      stop("helper-exit")
      if quick && !testMode { scheduleTrustedRestart() } else {
        trustedQuickExits = 0
        startTrustedListener()
      }
      return
    }
    if pocket {
      // `session -` may already have cleared `connected` after a normal session.
      let joined = connected || pocketJoined
      // The helper says why the check failed. Without a reason, the old generic notice.
      if !joined, let reason = verifyFailure {
        notice = reason.notice
      } else if !joined && (submitted || verifyingPhone || codeEntry) {
        notice = VerifyFailure.generic
      }
      stop("helper-exit")
      ended = true
      if !joined && notice.isEmpty { notice = VerifyFailure.couldNotPair }
      // The reason line can still be in the pipe when the exit is handled first.
      if !joined { exitedPocket = task }
      startTrustedListener()
      return
    }
    let web = browser
    stop("helper-exit")
    if web {
      startTrustedListener()
      return
    }
    if privateMode && paired && !popoverOpen {
      privateSharing(false)
      notice = Model.privateSharingStoppedNotice
      return
    }
    notice =
      "Couldn’t run the host. Stop any Terminal copy of Pairhop and check Keychain access, then turn sharing on again."
  }
  static let privateSharingStoppedNotice = "Private sharing stopped unexpectedly. Choose Pairhop XR to try again."

  var canEnterPrivateSharing: Bool { !connected && (!trustedListening || trustedIdle) }
  private var canOfferPairXR: Bool {
    !privateMode && !running && !browser && !connected && !remote && !poppedOut
      && !installingMic && !pairing && !verifyingPhone && !codeEntry && !submitted && !handoffInProgress
  }
  var showsPairXRShortcut: Bool { canOfferPairXR && !voiceSetup }
  var canPairXR: Bool {
    canOfferPairXR && canEnterPrivateSharing && !recovering && !quitting && !isLockedNow
      && (child == nil || pocket || trustedIdle)
  }
  func setPrivateQRVisible(_ visible: Bool) {
    showsPrivateQR = visible && running && qr != nil
  }
  func pairXR() {
    guard canPairXR else { return }
    cancelPermissionWait()
    privateSharing(true)
    voiceSetup = false
    notice = forgetPending ? forgetFailedNotice : ""
  }
  func privateSharing(_ active: Bool) {
    guard !handoffInProgress, !connected, !active || canEnterPrivateSharing else { return }
    let leavingPrivateMode = privateMode && !active
    if pocket || trustedListening || (leavingPrivateMode && child != nil) { stop("private-mode") }
    if leavingPrivateMode { notice = forgetPending ? forgetFailedNotice : "" }
    privateMode = active
    if !active {
      shareSecondDisplay = false
      if localCodeAllowed { startPocket() }
      startTrustedListener()
    }
  }
  var deviceHandoffDestination: DeviceHandoff.Destination? {
    guard popoverOpen, paired, connected, child != nil, !handoffInProgress,
      !browser, !poppedOut, !remote, !recovering, !installingMic, !quitting, !isLockedNow
    else { return nil }
    if !privateMode && (trustedListening || (pocket && pairedHoldsTrust)) { return .glasses }
    if privateMode && running { return .phone }
    return nil
  }
  private var localHandoffEvent: Bool {
    testMode || (NSApp.currentEvent?.cgEvent != nil && PairhopPointer.localConsentEvent)
  }
  func requestDeviceHandoff() {
    guard localHandoffEvent, let destination = deviceHandoffDestination else { return }
    handoffRequest = DeviceHandoff(destination: destination)
  }
  func decideDeviceHandoff(_ id: UUID, allow: Bool) {
    guard localHandoffEvent, let request = handoffRequest, request.id == id else { return }
    handoffRequest = nil
    guard allow, request.destination == deviceHandoffDestination, let old = child else { return }
    handoffDestination = request.destination
    handoffInProgress = true
    retiringHandoffHelper = old
    stop("device-handoff")
    shareSecondDisplay = false
    advanceDeviceHandoff()
    if handoffInProgress {
      handoffWatch = Task { [weak self] in
        while !Task.isCancelled {
          do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
          guard let self, self.handoffInProgress else { return }
          self.advanceDeviceHandoff()
        }
      }
    }
  }
  func cancelDeviceHandoff() {
    guard localHandoffEvent else { return }
    handoffRequest = nil
    handoffDestination = nil
    advanceDeviceHandoff()
  }
  func advanceDeviceHandoff() {
    guard let old = retiringHandoffHelper else { return }
    if isLockedNow || quitting || !paired { handoffDestination = nil }
    let runningOld = (testMode ? testHandoffHelperRunning?(old) : nil) ?? old.isRunning
    guard !runningOld else { return }
    // Do not start a new viewer until Skydive and CoreAudio have released the old input.
    if micGlue && (listening.stopping || mic.claimed()) { return }
    let destination = handoffDestination
    handoffDestination = nil
    handoffInProgress = false
    retiringHandoffHelper = nil
    handoffWatch?.cancel()
    handoffWatch = nil
    switch destination {
    case .glasses:
      privateMode = true
      share(true)
    case .phone:
      privateSharing(false)
    case nil:
      startTrustedListener()
    }
  }
  func installDriver() {
    // Local consent only. No launch, web URL or remote message calls this action.
    guard (installer != nil || !testMode), popoverOpen, !handoffInProgress, !installingMic, child == nil, !viewOnly else { return }
    if installer == nil {
      refresh()
      guard !driver, !needsRestart else { return }
    }
    installingMic = true
    installFailed = false
    trace("mic install started")
    Task { @MainActor in
      let result: MicrophoneSetup.Result
      if let installer { result = await installer() } else { result = await MicrophoneSetup.install() }
      if installer == nil { refresh() }
      installingMic = false
      installFailed = result == .failed || (result == .installed && !driver && !needsRestart)
      trace("mic install finished")
      if !popoverOpen && !driver && result != .cancelled { showSetup?() }
      // Whatever happened, nobody may be left without a listener: it comes back whether or not the
      // menu is open (it was reopened during the install), unless the voice steps are showing.
      startTrustedListener()
    }
  }
  func openPairhop() {
    NSWorkspace.shared.open(pairhopSite)
  }
  func connectBrowser(_ url: URL) {
    guard let u = URLComponents(url: url, resolvingAgainstBaseURL: false),
      u.scheme == "pocketdive-voice", u.host == "connect", u.path == "/",
      u.user == nil, u.password == nil, u.port == nil, u.query == nil,
      let key = u.fragment, key.utf8.count == 64,
      key.allSatisfy({ $0.isASCII && $0.isHexDigit })
    else { return }
    if (pocket || trustedListening) && !connected { stop("browser-voice") }
    guard !handoffInProgress, child == nil else {
      showMessage("Pairhop is busy", "End your current session or switch off private sharing before connecting Pairhop.")
      return
    }
    driver = (driverProbe ?? { Inputs.cable != nil })()
    guard driver || (testMode && driverProbe == nil) else {
      showMessage("Finish voice setup", "Open Pairhop in the menu bar and enable your phone microphone. You can still share your screens and phone camera.")
      // The listener was stopped to make room. Nothing runs now, so put it back.
      startTrustedListener()
      return
    }
    notice = forgetPending ? forgetFailedNotice : ""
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
      guard p.arguments == ["-panel", "-web-voice", "-demo"] else { stop("bad-browser-args"); return }
    } else {
      let alert = NSAlert()
      alert.messageText = "Connect phone voice to this Mac?"
      alert.informativeText = "Check that Pairhop shows " + code.prefix(3) + " " + code.suffix(3) +
        ". When you unmute the phone, Pairhop can use your phone as the Mac microphone and start Skydive. Other apps using that input may hear you. Mute to stop."
      alert.addButton(withTitle: "Cancel")
      alert.addButton(withTitle: "Allow this session")
      prompt = alert
      NSApp.activate(ignoringOtherApps: true)
      let allowed = alert.runModal() == .alertSecondButtonReturn
      prompt = nil
      guard child === p else { return }
      guard allowed else { stop("declined"); return }
    }
    do { try input?.fileHandleForWriting.write(contentsOf: Data(("allow " + code + "\n").utf8)) }
    catch { stop("write-failed") }
  }
  /// The audio calls behind the mic hand back. Live in the app; only a self-test model has another.
  var mic: MicIO { micOverride ?? .live }
  private var micOverride: MicIO?
  /// Self-test only: inert unless testMode, so production can never run on a fake.
  func useMic(_ io: MicIO) { if testMode { micOverride = io } }
  /// A self-test model with fake audio runs the real glue; any other test model skips it.
  private var micGlue: Bool { !testMode || micOverride != nil }
  /// How long to wait before trying the restore again when there is no input to go back to.
  var restoreRetryEvery: Duration = .seconds(3)
  let restoreRetry = ReleaseWatch()
  /// How often a pending hand back looks at Skydive again.
  var releaseWatchEvery: Duration = .seconds(1)
  /// Phone voice is live and "sync Skydive" is on: start Skydive listening. Not while "use the phone"
  /// is off and the cable is still held from the last session: that hand back is confirming a stop,
  /// and starting Skydive would put it on the cable.
  private func startSkydiveForVoice() {
    guard micGlue, autoListen, automatic || !mic.holdsCable() else { return }
    listening.trace = { [weak self] in self?.trace($0) }
    listening.start(remote: true)
  }
  func route() {
    guard micGlue else { return }
    if !voice { finishListening(); return }
    cancelRelease()
    stopRequest = nil
    if automatic {
      if !mic.activate() { notice = "Couldn’t switch to the device microphone. Check voice setup and try again." }
    } else if mic.needsMuteConfirmation() {
      // Phone voice is live but the Mac input is the phone cable and "use the phone" is off:
      // the Mac mic comes back only once Skydive is confirmed not listening, as after End.
      listening.trace = { [weak self] in self?.trace($0) }
      listening.finish(force: true, mayPress: { [weak self] in self?.mic.holdsCable() == true }) { [weak self] confirmed in
        guard let self, !automatic else { return }
        afterStop(confirmed)
      }
    } else {
      _ = mic.restore()
    }
  }
  func feedback(_ line: String) {
    guard pocket || trustedListening, connected, !recovering, !viewOnly, !testMode, let input else { return }
    try? input.fileHandleForWriting.write(contentsOf: Data((line + "\n").utf8))
  }
  /// Do not expose the physical Mac mic to a listener that may still be on.
  private func afterStop(_ confirmed: Bool) {
    if confirmed { releaseInput() } else if !quitting && mic.needsMuteConfirmation() { watchRelease() }
  }
  private func finishListening() {
    guard micGlue else { return }
    listening.trace = { [weak self] in self?.trace($0) }
    // Phone voice was the Mac's mic: stop Skydive however it was started. A leftover claim with
    // another input selected is not that: it never presses Mute in a Skydive on the person's own mic.
    let explicitStop = stopRequest != nil || quitting
    listening.finish(force: explicitStop || mic.needsMuteConfirmation(), mayPress: { [weak self] in
      explicitStop || self?.mic.holdsCable() == true
    }) { [weak self] confirmed in
      guard let self, !voice else { return }
      afterStop(confirmed)
      if let id = stopRequest {
        stopRequest = nil
        feedback((confirmed ? "stopped " : "unknown ") + id)
      }
    }
  }
  func retryMicrophoneRelease() {
    guard !voice, mic.claimed() else { return }
    restoreRetry.cancel()
    finishListening()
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
    if let old = retiringHandoffHelper, old.isRunning { old.terminate() }
    cancelRelease()
    stop("quit")
    guard micGlue, listening.stopping else { return false }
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
  /// Put the old input back on launch once Skydive is confirmed not capturing.
  static func recoverInput() { releaseAtLaunch() }
  func clearSession() {
    handoffRequest = nil
    clearPairhop()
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
    privatePeerAddress = nil
    privateXrClient = nil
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
  func copyPrivateInvitation(to board: NSPasteboard = .general, expiresAfter: Duration = .seconds(60)) {
    guard privateMode, running, child != nil, let privateInvitation, qr != nil else { return }
    clearCopiedPrivateInvitation()

    let item = NSPasteboardItem()
    item.setString(privateInvitation, forType: .string)
    item.setString("", forType: .init("org.nspasteboard.ConcealedType"))
    item.setString("", forType: .init("org.nspasteboard.TransientType"))
    board.prepareForNewContents(with: .currentHostOnly)
    guard board.writeObjects([item]) else { return }
    privatePasteboard = (board, board.changeCount)
    privateInvitationCopied = true
    privatePasteboardExpiry = Task { [weak self] in
      do { try await Task.sleep(for: expiresAfter) } catch { return }
      self?.clearCopiedPrivateInvitation()
    }
  }
  func clearCopiedPrivateInvitation() {
    privatePasteboardExpiry?.cancel()
    privatePasteboardExpiry = nil
    guard let copy = privatePasteboard else { return }
    privatePasteboard = nil
    privateInvitationCopied = false
    if copy.board.changeCount == copy.changeCount { copy.board.clearContents() }
  }
  func stop(_ reason: String = "unspecified") {
    trace("stop \(reason)")
    if reason != "device-handoff" { handoffDestination = nil }
    if remote { remote = false; RemotePair.clear(); RemotePair.clearCode() }
    displayTask?.cancel()
    displayTask = nil
    verifyFailure = nil
    rotate?.cancel()
    rotate = nil
    idleStop?.cancel()
    idleStop = nil
    pairing = false
    verifyingPhone = false
    phoneDigits = ""
    submitted = false
    pairCode = nil
    codeEntry = false
    let graceful = (pocket || trustedListening) && connected
    pocket = false
    trustedListening = false
    pairedHoldsTrust = false
    trustedBusyUntil = .distantPast
    candidateTrust = nil
    pendingPhoneName = nil
    pocketJoined = false
    voiceSetup = false
    if trustedForcedViewOnly { viewOnly = false; trustedForcedViewOnly = false }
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
    guard !handoffInProgress else { return }
    notice = forgetPending ? forgetFailedNotice : ""
    guard on else {
      stop("sharing-off")
      if privateMode && paired { privateSharing(false) }
      return
    }
    guard child == nil else { return }
    guard let ip = testMode ? "127.0.0.1" : privateAddress() else {
      notice = "Connect to a private network and try again."
      return
    }
    address = ip
    let flags = testMode ? ["-panel", "-demo"] : ["-panel", "-ip", ip]
    launch(flags + (shareSecondDisplay ? ["-second-display"] : []))
  }
  private func launch(_ arguments: [String], key: String? = nil) {
    guard !handoffInProgress else { return }
    pairhopLastSession = 0
    let mode = arguments.contains("-trusted") ? "trusted" : arguments.contains("-pocket") ? "pocket"
      : arguments.contains("-web-voice") ? "browser" : "remote"
    var count = 0
    if let i = arguments.firstIndex(of: "-displays"), arguments.indices.contains(i + 1) {
      count = arguments[i + 1].split(separator: ",").count
    }
    if let launcher {
      trace("launch \(mode) displays=\(count)")
      launcher(arguments)
      return
    }
    let p = Process()
    let pipe = Pipe()
    let control = Pipe()
    p.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pairhop-host")
    p.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    environment["POCKETDIVE_SITE"] = pairhopSite.absoluteString
    environment["POCKETDIVE_TURN_ACCESS"] = nil
    // This Mac's name, for the welcome. Display only; never argv.
    environment["POCKETDIVE_NAME"] = Model.macName
    if arguments.contains("-pocket"), !testMode, let access = TurnAccess.access {
      environment["POCKETDIVE_TURN_ACCESS"] = access
    }
    p.environment = environment
    p.standardOutput = pipe
    p.standardInput = control
    let errors = Pipe()
    p.standardError = errors
    p.terminationHandler = { [weak self] task in
      Task { @MainActor in self?.helperExited(task) }
    }
    do {
      try p.run()
      trace("launch \(mode) pid=\(p.processIdentifier) displays=\(count)")
      child = p
      input = control
      // Only lines that start with "trace " are kept. Nothing else the helper
      // says on stderr is read into the log.
      let errReader = errors.fileHandleForReading
      Task.detached { [weak self] in
        var pending = Data()
        while !Task.isCancelled {
          let next = errReader.availableData
          if next.isEmpty { break }
          pending.append(next)
          if pending.count > 64 * 1024 { pending.removeAll() }
          while let end = pending.firstIndex(of: 10) {
            let line = String(decoding: pending[..<end], as: UTF8.self)
            pending.removeSubrange(...end)
            await self?.helperStderr(line)
          }
        }
      }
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
    } catch { stop("launch-failed"); notice = "The host helper couldn’t start. Reinstall Pairhop." }
  }
  func take(_ line: String, from process: Process) -> Bool {
    guard child === process else {
      // The helper printed `trust revoked` and exited. If its exit was handled
      // first, the line still counts: only a trusted helper we launched gets here.
      if line == "trust revoked", exitedTrusted === process {
        exitedTrusted = nil
        revokeTrust()
      }
      // The same for the reason a pairing failed: the exit was handled first.
      if exitedPocket === process, let reason = Model.verifyFailure(line) {
        exitedPocket = nil
        if notice == VerifyFailure.generic || notice == VerifyFailure.couldNotPair { notice = reason.notice }
      }
      return false
    }
    event(line)
    return true
  }
  /// `verify failed wrong|timeout|left` (no digits), nil for any other line.
  static func verifyFailure(_ line: String) -> VerifyFailure? {
    guard let reason = line.hasPrefix("verify failed ") ? String(line.dropFirst(14)) : nil else { return nil }
    return VerifyFailure(rawValue: reason)
  }
  private var pairhopViewerConnected: Bool {
    connected && !browser && !recovering && !quitting && !isLockedNow &&
      (pocket || trustedListening || (running && privatePeerAddress != nil))
  }
  private var privatePairhopViewer: Bool { running && !browser && !pocket && !trustedListening }
  private var pairhopActiveDisplays: [CGDirectDisplayID] {
    if let displayProvider { return displayProvider() }
    // Use the helper's capture ordering for legacy second-display sharing.
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var active = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &active, &count) == .success else { return [] }
    return Array(active.prefix(Int(count)))
  }
  private var pairhopMainDisplay: CGDirectDisplayID {
    testMode ? (pairhopActiveDisplays.first ?? 0) : CGMainDisplayID()
  }
  private var firstExtendedDisplay: CGDirectDisplayID? {
    Self.firstExtendedDisplay(in: pairhopActiveDisplays, main: pairhopMainDisplay,
      excluding: pairhopVirtualDisplay?.displayID) {
      !testMode && CGDisplayMirrorsDisplay($0) != kCGNullDirectDisplay
    }
  }
  static func firstExtendedDisplay(in displays: [CGDirectDisplayID], main: CGDirectDisplayID,
                                   excluding virtual: CGDirectDisplayID?,
                                   isMirrored: (CGDirectDisplayID) -> Bool) -> CGDirectDisplayID? {
    displays.first { $0 != main && $0 != virtual && !isMirrored($0) }
  }
  private var canPostPairhopPointer: Bool {
    testMode ? testPairhopPointer != nil : AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()
  }
  private func sendPairhopDecision(_ session: UInt64, _ kind: PairhopPermission, allow: Bool,
                                   display: CGDirectDisplayID? = nil) -> Bool {
    let suffix = display.map { " " + String($0) } ?? ""
    return send(Data("ph-decision \(session) \(kind.rawValue) \(allow ? 1 : 0)\(suffix)\n".utf8))
  }

  private func updatePrivateSkydiveStatus() {
    guard let session = pairhopSession, let input, privatePairhopViewer, pairhopViewerConnected,
          voice || pairhopSkydiveStatus != .idle else { return }
    let status = listening.privateViewerStatus()
    guard status != pairhopSkydiveStatus else { return }
    pairhopSkydiveStatus = status
    // Advisory status. A write failure must not interrupt audio cleanup.
    try? input.fileHandleForWriting.write(contentsOf: Data("ph-skydive \(session) \(status.rawValue)\n".utf8))
  }

  private func watchPrivateSkydiveStatus() {
    updatePrivateSkydiveStatus()
    guard privatePairhopViewer else { return }
    let interval = pairhopStatusInterval
    pairhopStatusTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: interval) } catch { return }
        guard !Task.isCancelled, let self else { return }
        updatePrivateSkydiveStatus()
      }
    }
  }

  private func clearPairhop() {
    pairhopStatusTask?.cancel()
    pairhopStatusTask = nil
    pairhopSkydiveStatus = .idle
    pairhopSession = nil
    pairhopConsent = nil
    pairhopControlActive = false
    pairhopVerifiedDevice = nil
    rememberPairhopDevice = false
    pairhopRequiresManualControl = false
    pairhopSharedDisplay = nil
    pairhopVirtualDisplay?.close()
    pairhopVirtualDisplay = nil
  }

  func revokePairhopControl(requireManualApproval: Bool = true) {
    guard pairhopControlActive, let session = pairhopSession else { return }
    if requireManualApproval { pairhopRequiresManualControl = true }
    pairhopControlActive = false
    _ = sendPairhopDecision(session, .control, allow: false)
    updateIcon?()
  }

  var canRememberPairhopDevice: Bool {
    guard pairhopConsent == .control, privatePairhopViewer, let fingerprint = pairhopVerifiedDevice else { return false }
    return !pairhopRememberedDevices.contains(fingerprint)
  }

  func setRememberPairhopDevice(_ remember: Bool) {
    guard (testMode || PairhopPointer.localConsentEvent), canRememberPairhopDevice else { return }
    rememberPairhopDevice = remember
  }

  func forgetPairhopDevice(_ fingerprint: String) {
    guard (testMode || PairhopPointer.localConsentEvent), pairhopRememberedDevices.remove(fingerprint) != nil else { return }
    defaults.set(pairhopRememberedDevices.sorted(), forKey: Self.pairhopRememberedDevicesKey)
    if pairhopVerifiedDevice == fingerprint { revokePairhopControl() }
  }

  private func approvePairhopControl(_ session: UInt64, remembering fingerprint: String? = nil) {
    guard canPostPairhopPointer else {
      _ = sendPairhopDecision(session, .control, allow: false)
      notice = "Allow Screen Recording and Accessibility on this Mac before approving control."
      return
    }
    pairhopControlActive = sendPairhopDecision(session, .control, allow: true) && pairhopSession == session
    if pairhopControlActive, let fingerprint {
      pairhopRememberedDevices.insert(fingerprint)
      defaults.set(pairhopRememberedDevices.sorted(), forKey: Self.pairhopRememberedDevicesKey)
    }
    updateIcon?()
  }

  func decidePairhop(_ allow: Bool) {
    guard testMode || PairhopPointer.localConsentEvent else { return }
    guard let kind = pairhopConsent, let session = pairhopSession else { return }
    let remember = rememberPairhopDevice && canRememberPairhopDevice ? pairhopVerifiedDevice : nil
    pairhopConsent = nil
    rememberPairhopDevice = false
    guard allow, pairhopViewerConnected else {
      _ = sendPairhopDecision(session, kind, allow: false)
      return
    }
    switch kind {
    case .control:
      approvePairhopControl(session, remembering: remember)
    case .second:
      guard privatePairhopViewer, let display = firstExtendedDisplay else {
        _ = sendPairhopDecision(session, .second, allow: false)
        notice = "No extended display is available."
        return
      }
      if sendPairhopDecision(session, .second, allow: true, display: display) {
        pairhopSharedDisplay = display
        pairhopVirtualDisplay?.close()
        pairhopVirtualDisplay = nil
      }
    case .virtual:
      guard privatePairhopViewer, !testMode, PairhopVirtualDisplay.isSupported else {
        _ = sendPairhopDecision(session, .virtual, allow: false)
        notice = "Virtual displays are unavailable on this Mac."
        return
      }
      do {
        let display = try pairhopVirtualDisplay ?? PairhopVirtualDisplay()
        if sendPairhopDecision(session, .virtual, allow: true, display: display.displayID) {
          pairhopVirtualDisplay = display
          pairhopSharedDisplay = display.displayID
        }
      } catch {
        _ = sendPairhopDecision(session, .virtual, allow: false)
        notice = "Couldn’t add a virtual display."
      }
    }
  }

  private func pairhopEvent(_ line: String) {
    guard line.utf8.count <= 140 else { return }
    let words = line.split(separator: " ", omittingEmptySubsequences: false)
    guard words.count >= 2, let session = UInt64(words[1]), session > 0,
      String(session) == words[1] else { return }
    if words.count == 2 && words[0] == "ph-start" {
      guard pairhopViewerConnected, pairhopSession == nil, session > pairhopLastSession else { return }
      pairhopSession = session
      pairhopLastSession = session
      watchPrivateSkydiveStatus()
      return
    }
    guard pairhopSession == session else { return }
    if words.count == 2 && words[0] == "ph-end" {
      clearPairhop()
      updateIcon?()
      return
    }
    guard pairhopViewerConnected else { return }
    switch words[0] {
    case "ph-device":
      guard privatePairhopViewer, pairhopVerifiedDevice == nil, words.count == 3 else { return }
      let fingerprint = String(words[2])
      guard Self.validDigest(fingerprint) else { return }
      pairhopVerifiedDevice = fingerprint
    case "ph-request":
      guard words.count == 3, let kind = PairhopPermission(rawValue: String(words[2])) else { return }
      if pairhopConsent != nil {
        if pairhopConsent != kind { _ = sendPairhopDecision(session, kind, allow: false) }
        return
      }
      if kind != .control && !privatePairhopViewer {
        _ = sendPairhopDecision(session, kind, allow: false)
        return
      }
      revokePairhopControl(requireManualApproval: false)
      guard pairhopSession == session else { return }
      if kind == .control, !pairhopRequiresManualControl, privatePairhopViewer, let fingerprint = pairhopVerifiedDevice,
         pairhopRememberedDevices.contains(fingerprint) {
        approvePairhopControl(session)
        return
      }
      rememberPairhopDevice = false
      pairhopConsent = kind
      showSetup?()
    case "ph-release":
      guard words.count == 3, words[2] == "control" else { return }
      if pairhopConsent == .control { pairhopConsent = nil }
      rememberPairhopDevice = false
      let hadControl = pairhopControlActive
      pairhopControlActive = false
      if hadControl { updateIcon?() }
    case "ph-pointer":
      guard pairhopControlActive, pairhopConsent == nil, canPostPairhopPointer,
        let pointer = PairhopPointer.parse(words.dropFirst(2)), pairhopActiveDisplays.contains(pointer.display)
      else { return }
      if privatePairhopViewer {
        let secondary = pairhopSharedDisplay ?? (shareSecondDisplay ? firstExtendedDisplay : nil)
        guard pointer.display == pairhopMainDisplay || pointer.display == secondary else { return }
      } else if !launchedDisplays.contains(pointer.display) { return }
      if testMode { testPairhopPointer?(pointer) }
      else { pointer.post() }
    default: return
    }
  }

  func event(_ line: String) {
    if line.hasPrefix("ph-") {
      pairhopEvent(line)
      return
    }
    let kind = PairingTrace.lineKind(line)
    if !PairingTrace.noisyKinds.contains(kind) {
      let word = String(kind.split(separator: " ").first ?? "")
      if PairingTrace.chattyKinds.contains(word) { traceInfo("line " + kind) } else { trace("line " + kind) }
    }
    let parts = line.split(separator: " ", maxSplits: 1)
    guard parts.count == 2 else { return }
    let value = String(parts[1])
    switch parts[0] {
    case "pocket":
      guard pocket else { return }
      // A mismatched helper must never send the phone to a different website.
      guard value.hasPrefix(pairhopSite.absoluteString + "/#pocket="), let code = makeCode(value) else {
        stop("bad-link")
        notice = "Couldn’t create a Pairhop code. Reopen the app and try again."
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
    case "code":
      // Consumed here. The digits are never traced or logged.
      guard pocket, value.utf8.count == 6, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
      pairCode = value
      // Remote mode has nobody at the Mac: the digits go to a 0600 file next to the link. Never traced.
      if remote { RemotePair.saveCode(value) }
    case "verify":
      // The helper says why the check failed just before it exits.
      if let reason = Model.verifyFailure(line) {
        if pocket { verifyFailure = reason }
        return
      }
      if value == "entry" {
        // A new phone enters the code the Mac is showing. Nothing to type here.
        guard pocket, !connected, !submitted, !verifyingPhone, !codeEntry
        else { stop("unexpected-verify"); return }
        qr = nil
        pairing = true
        codeEntry = true
        if remote { RemotePair.clear() }
        return
      }
      guard pocket, !connected, !submitted, !verifyingPhone, !codeEntry, value == "phone"
      else { stop("unexpected-verify"); return }
      qr = nil
      pairing = true
      pairCode = nil
      if remote { RemotePair.clearCode() }
      verifyingPhone = true
      if remote { RemotePair.clear() }
      // Bring the code field back if the menu was closed while the phone
      // joined, then bring the app forward with the cursor in the field, so
      // digits typed here (a remote-desktop keyboard too) land in it.
      if !attending { openPopover?() }
      codeFocus += 1
      focusVerification?()
    case "recovering":
      guard pocket || trustedListening, connected else { return }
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
      guard pocket || trustedListening, connected else { return }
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
      guard !browser, !pocket, !trustedListening else { return }
      guard value.hasPrefix("R1:"), let code = makeCode(value) else {
        stop("invalid-private-invitation")
        notice = "Couldn’t create a private invitation. Try turning on Sharing again."
        return
      }
      clearCopiedPrivateInvitation()
      privateInvitation = value
      qr = code
      running = true
      setPrivateQRVisible(privateMode && paired)
      updateIcon?()
      if !testMode && !CGPreflightScreenCaptureAccess() {
        notice = "Allow Screen Recording in Settings to share the Mac’s display."
      }
    case "device":
      phoneNamed(value)
    case "trust":
      handleTrust(value)
    case "xr-client":
      guard running, connected, !browser, !pocket, !trustedListening, let privatePeerAddress else { return }
      let device: String
      switch value {
      case "aura": device = "Pairhop XR · XREAL Aura"
      case "android": device = "Pairhop XR · Android"
      case "ios": device = "iPhone"
      case "meta": device = "iPhone · Meta glasses"
      default: return
      }
      privateXrClient = value
      peer = device + " · " + privatePeerAddress
      updateIcon?()
    case "session":
      if value == "-" {
        if trustedListening {
          // A trusted session ended: only the session. stop() sees it was
          // connected, so the helper gets time to seal its close notice.
          stop("session-ended")
          startTrustedListener()
        } else {
          if pocket { ended = true }
          clearSession()
        }
      } else if value == "trusted" {
        acceptTrustedSession()
      } else {
        // The headless listener never reports a code pairing or anything else.
        if trustedListening { stop("unexpected-session"); return }
        if pocket {
          guard submitted || codeEntry, value == "pocket" else { stop("unexpected-session"); return }
          pairCode = nil
          if remote { RemotePair.clearCode() }
          pocketJoined = true
          connected = true
          qr = nil
          pairing = false
          rotate?.cancel()
          let owner = child
          closePopover?()
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            guard self.child === owner, self.pocket, self.connected else { return }
            do { try self.input?.fileHandleForWriting.write(contentsOf: Data("visible\n".utf8)) }
            catch { self.stop("write-failed") }
          }
        }
        if !testMode && (pocket || browser) && activeSession == nil {
          activeSession = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled], reason: "Pairhop phone session")
        }
        privateXrClient = nil
        privatePeerAddress = browser || pocket ? nil : value
        peer = browser || pocket ? "iPhone browser" : "Private viewer · " + value
        connected = true
        updateIcon?()
      }
    case "voice":
      voice = value == "1"
      level = 0
      route()
      if voice { startSkydiveForVoice() }
      updateIcon?()
    case "stop-listening":
      guard pocket || trustedListening, connected, !recovering, !viewOnly, micGlue, !voice, autoListen,
        let number = UInt32(value), number > 0, String(number) == value else { return }
      stopRequest = value
      finishListening()
    case "peak": level = min(18, Int(18 * sqrt(Double(value).map { $0 / 32768 } ?? 0)))
    case "delay": delay = value + " ms"
    case "error":
      switch value {
      case "pair": notice = "This connection expired or was interrupted. Try a fresh code."
      case "audio": notice = "Voice is unavailable. Finish microphone setup and restart your Mac."
      case "access": notice = "Allow Pairhop in Accessibility, then retry."
      case "trust": notice = forgetPending ? forgetFailedNotice : ""
      default: notice = "Allow Pairhop in Screen Recording, then quit and reopen Pairhop."
      }
    default: break
    }
  }
  /// `trust seen <digest>` and `trust revoked`, from a trusted helper only.
  private func handleTrust(_ value: String) {
    if value == "revoked" {
      // The phone forgot this Mac. Only a trusted helper may delete T.
      if trustedListening || pairedHoldsTrust { revokeTrust() } else { stop("phone-ended") }
    } else if value == "stored" {
      // The iPhone app confirmed it saved T on this code-approved session. Only
      // then does the candidate become the trusted key. A browser never confirms.
      guard pocket, connected, !trustedListening, let candidate = candidateTrust else { return }
      trustStore.save(candidate)
      if trustStore.load() == candidate { forgetPending = false }
      pairedHoldsTrust = true
      candidateTrust = nil
      lastSeen = nil
      // The name belongs to the phone that now holds T. A phone that sent none leaves no old name behind.
      if let name = pendingPhoneName { saveName(name) } else { clearName() }
      pendingPhoneName = nil
      trustRevision += 1
      if trustStore.load() != candidate { notice = "Couldn’t save your trusted iPhone to the Keychain." }
    } else if trustedListening || pairedHoldsTrust, let digest = value.hasPrefix("seen ") ? String(value.dropFirst(5)) : nil,
      Model.validDigest(digest)
    {
      lastSeen = digest
      if trustedListening { trustedBusyUntil = Date().addingTimeInterval(Model.trustedBusyWindow) }
    }
  }
  private func revokeTrust() {
    stop("revoke")
    trustedRetry?.cancel()
    trustedRetry = nil
    // A delete that fails keeps the row and says so. Nothing is relaunched with
    // a key the phone no longer holds, and nothing looks forgotten.
    if trustStore.clear() {
      forgetPending = false
      lastSeen = nil
      clearName()
      if notice == forgetFailedNotice { notice = "" }
    } else {
      trace("revoke delete failed")
      forgetPending = true
      notice = forgetFailedNotice
    }
    trustRevision += 1
  }
  /// The paired iPhone connected with no code. Fail closed unless the headless
  /// listener is running and nothing else is on screen.
  private func acceptTrustedSession() {
    guard trustedListening, !connected, !pocket, !browser, !privateMode, !isLockedNow, qr == nil else {
      stop("unexpected-trusted-session")
      return
    }
    // Never start capture with the menu open.
    if popoverOpen { closePopover?() }
    guard child != nil, send(Data("visible\n".utf8)) else {
      stop("not-armed")
      scheduleTrustedRestart()
      return
    }
    trustedQuickExits = 0
    peer = "Your iPhone"
    if let name = pendingPhoneName { saveName(name) }
    pendingPhoneName = nil
    connected = true
    if !testMode && activeSession == nil {
      activeSession = ProcessInfo.processInfo.beginActivity(
        options: [.idleSystemSleepDisabled], reason: "Pairhop phone session")
    }
    updateIcon?()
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
        notice = "Approve Pairhop in System Settings → Login Items."
      }
    } catch { notice = "Install Pairhop in Applications to use Open at login." }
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
  private var menuAnchor = CGRect.zero
  private var menuArea = CGRect.zero
  private var modeTimer: Timer?
  private let glassesStatus = GlassesStatus()
  func applicationDidFinishLaunching(_ n: Notification) {
    model.testMode = CommandLine.arguments.contains("--self-test")
    if model.testMode {
      model.share(true)
      // A Timer, not a dispatch block: the checks pump the run loop while they
      // wait, and only a run loop callback lets queued tasks run inside that.
      Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in MainActor.assumeIsolated {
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
          && brand == "Pairhop" && art?.isValid == true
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
      } }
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
    model.focusVerification = { [weak self] in self?.focusCodeField() }
    model.showSetup = { [weak self] in self?.showMenu() }
    pop.behavior = .transient
    pop.animates = false
    let host = NSHostingController(rootView: Panel(m: model) { [weak self] size in
      // Apply the SwiftUI size after the current layout pass.
      DispatchQueue.main.async {
        guard let pop = self?.pop, pop.isShown, size.width > 0, size.height > 0, pop.contentSize != size else { return }
        pop.contentSize = size
      }
    })
    host.sizingOptions = []
    pop.contentViewController = host
    let center = NSWorkspace.shared.notificationCenter
    center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
    center.addObserver(
      self, selector: #selector(resignedActive), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
    for event in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
      center.addObserver(self, selector: #selector(maybeUnlocked), name: event, object: nil)
    }
    // Monitors coming and going: an idle listener follows the current display list.
    NotificationCenter.default.addObserver(
      self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    // Voice can become ready while nobody is looking: look again on activation and slowly.
    NotificationCenter.default.addObserver(
      self, selector: #selector(recheckMode), name: NSApplication.didBecomeActiveNotification, object: nil)
    modeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.model.recheckTrustedMode() }
    }
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(screenLocked), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(maybeUnlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    RemotePair.listen(model)
    // A paired iPhone can connect with nobody at the Mac, so wait for it from launch.
    model.screenLocked = Self.sessionLocked()
    model.resumePendingForget()
    model.startTrustedListener()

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
    if model.shouldPopOut && !model.testMode {
      model.trace("popover closed, popping out")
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
      let frame = MenuPlacement.frame(size: window.frame.size, anchor: menuAnchor, visible: menuArea, margin: 8)
      window.setFrameTopLeftPoint(NSPoint(x: frame.minX, y: menuArea.maxY - 8))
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
    model.trace("popover shown")
    guard let window = pop.contentViewController?.view.window else { return }
    // NSPopover positions its own window as contentSize changes.
    window.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 4)
  }
  /// Lock, sleep, fast user switching: stop everything, including the trusted listener.
  @objc func willSleep() { stopEverything("sleep") }
  @objc func resignedActive() { stopEverything("resign-active") }
  @objc func screenLocked() { stopEverything("lock") }
  private func stopEverything(_ reason: String) {
    model.cancelPermissionWait()
    model.screenDidLock(reason)
    pop.performClose(nil)
    pairWindow?.close()
  }
  @objc func screensChanged() {
    if pop.isShown, let button = item.button, let window = button.window, let screen = window.screen ?? NSScreen.main {
      updateMenuBounds(button, in: window, on: screen)
    }
    model.displaysChanged()
    glassesStatus.update(mode: model.glassesMode)
  }
  @objc func recheckMode() { model.recheckTrustedMode() }
  /// A phone joined and the six digits are due: bring the app forward and make
  /// the menu or the pop-out key, so typing lands in the field.
  func focusCodeField() {
    NSApp.activate()
    if let pairWindow {
      pairWindow.makeKeyAndOrderFront(nil)
    } else if pop.isShown {
      pop.contentViewController?.view.window?.makeKey()
    }
  }
  static func sessionLocked() -> Bool { Model.systemSessionLocked() }
  /// Unlock, wake and switching back. Waking can leave the lock screen up, so ask the session.
  @objc func maybeUnlocked() {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
      guard let self, !Self.sessionLocked() else { return }
      self.model.screenDidUnlock()
    }
  }
  func application(_ app: NSApplication, open urls: [URL]) {
    if let url = urls.first, !CommandLine.arguments.contains("--self-test") {
      model.connectBrowser(url)
    }
  }
  func icon() {
    let badge = model.pairhopControlActive ? "cursorarrow" : model.voice ? "mic.fill" : model.connected ? "iphone.gen3" : model.running ? "display" : nil
    item.button?.image = MenuMark.image(status: badge)
    item.button?.toolTip = "Pairhop · " + model.status
    glassesStatus.update(mode: model.glassesMode)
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
    updateMenuBounds(b, in: window, on: screen)
    model.opened()
    if let host = pop.contentViewController as? NSHostingController<Panel> {
      pop.contentSize = host.sizeThatFits(in: CGSize(width: 358, height: model.menuHeight))
    }
    pop.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
    pop.contentViewController?.view.window?.makeKey()
  }
  private func updateMenuBounds(_ button: NSStatusBarButton, in window: NSWindow, on screen: NSScreen) {
    menuAnchor = window.convertToScreen(button.convert(button.bounds, to: nil))
    menuArea = screen.visibleFrame
    let height = min(650, max(120, menuArea.height - 60))
    if model.menuHeight != height { model.menuHeight = height }
  }
  func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMenu()
    return true
  }
  func applicationShouldTerminate(_ s: NSApplication) -> NSApplication.TerminateReply {
    model.quit { NSApp.reply(toApplicationShouldTerminate: true) } ? .terminateLater : .terminateNow
  }
  func applicationWillTerminate(_ n: Notification) { model.stop("terminate") }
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
