// SPDX-License-Identifier: GPL-3.0-only
import AVFAudio
import AVFoundation
import LocalAuthentication
import SwiftUI
import WebKit

/// What the Mac offered in its welcome. Voice needs the Mac's audio driver.
struct MenuCapabilities: Decodable, Equatable {
  var count = 1
  var voice = false
  var meter = false
  var sync = false
}

enum TalkState: Equatable {
  case off, starting, listening, stopping
  case notice(String)
}

/// Decides whether a camera start that finishes late may still turn the camera on.
struct MenuCameraGate {
  struct Ticket: Equatable { let stops, backgrounds: Int }
  private var stops = 0
  private var backgrounds = 0
  var ticket: Ticket { Ticket(stops: stops, backgrounds: backgrounds) }
  mutating func stop() { stops += 1 }
  mutating func background() { backgrounds += 1 }
  /// The permission prompt makes the scene inactive, which stops capture. Only a real background voids it.
  func survivesPrompt(_ old: Ticket) -> Bool { old.backgrounds == backgrounds }
  /// Capture itself needs an active scene and no stop since the start was asked.
  func allows(_ old: Ticket, active: Bool) -> Bool { active && old == ticket }
}

@MainActor
final class MenuViewer: NSObject, ObservableObject, WKNavigationDelegate {
  enum Phase {
    case connecting, verify(String), approved, reconnecting, waiting, failed(String)
  }

  @Published private(set) var phase = Phase.connecting {
    didSet {
      syncHold()
      syncLive()
    }
  }
  /// Paused: screen, mic and camera are off, but the Mac keeps the session
  /// and the reconnect key stays saved, so Resume needs no new scan.
  @Published private(set) var paused = UserDefaults.standard.bool(forKey: MenuViewer.pausedKey)
  static let pausedKey = "menuPaused"
  @Published private(set) var image: UIImage? {
    // Only the first frame and its loss change the activity.
    didSet { if (oldValue == nil) != (image == nil) { syncLive() } }
  }
  @Published private(set) var webView: WKWebView?
  @Published private(set) var capabilities = MenuCapabilities()
  @Published private(set) var display = 0
  @Published private(set) var touchControlAvailable = false
  @Published private(set) var touchControl = TouchControlMode.viewOnly {
    didSet {
      // Any end of the grant, including the Mac's own, drops what was waiting to go out.
      guard !touchControl.isGranted else { return }
      pacer.clear()
      pacerTimer?.cancel()
    }
  }
  private var pacer = PointerPacer()
  private var pacerTimer: Task<Void, Never>?
  @Published private(set) var talking = false {
    didSet { syncLive() }
  }
  @Published private(set) var startingMic = false {
    didSet { syncLive() }
  }
  private var micOnFirstFrame = SessionMicStart()
  private var micPermission = PrivateMicPermission()
  private var micStart: UUID?
  @Published private(set) var talk = TalkState.off {
    didSet {
      syncLive()
      // A notice explains the last problem, then clears itself.
      guard case .notice = talk, talk != oldValue else { return }
      let shown = talk
      noticeTimer?.cancel()
      noticeTimer = Task { [weak self] in
        try? await Task.sleep(for: .seconds(6))
        guard !Task.isCancelled, let self, self.talk == shown else { return }
        self.talk = .off
      }
    }
  }
  private var noticeTimer: Task<Void, Never>?
  @Published private(set) var cameraOn = false
  @Published private(set) var cameraBusy = false
  @Published private(set) var cameraNotice: String?
  private var camera: MenuCamera?
  private var cameraGate = MenuCameraGate()
  private var cameraNoticeTimer: Task<Void, Never>?
  @Published private(set) var level: Double = 0
  private var voice: Voice?
  private var turn = ""
  private var pendingStop = ""
  private var lastLevel = ContinuousClock.now
  private var lastAudio = ContinuousClock.now
  private var watchdog: Task<Void, Never>?
  private var statusTimer: Task<Void, Never>?
  private let document = Bundle.main.url(forResource: "MenuTransport", withExtension: "html")
  private var invite: MenuInvite?
  private var recovery: MenuInvite?
  private var attempt: Task<Void, Never>?
  private var deadline: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var reconnectUntil: ContinuousClock.Instant?
  private var failures = 0
  private var fastRetry = MenuFastRetry()
  private var active = false {
    didSet { syncLive() }
  }
  private var closed = false {
    didSet {
      syncHold()
      syncLive()
    }
  }
  private let liveSlot = LiveSlot()
  private var liveSync: Task<Void, Never>?
  /// Set by the home screen: ends this session and dismisses it, as the End button does.
  var onEndRequested: (() -> Void)?
  /// The app left the foreground at some point while this pairing was in flight.
  private var awayDuringPairing = false
  /// One background task for the whole pairing (connecting until the Mac approves or it fails).
  private lazy var hold = MenuBackgroundHold(
    begin: { [weak self] onExpiry in
      let id = UIApplication.shared.beginBackgroundTask(withName: "PairhopPairing") { [weak self] in
        // The app is about to be suspended, so the activity would go stale.
        MainActor.assumeIsolated { self?.endLive() }
        onExpiry()
      }
      #if DEBUG
        if id != .invalid, UIApplication.shared.applicationState == .background {
          menuTrace("pairing task begun in background, remaining \(UIApplication.shared.backgroundTimeRemaining)s")
        }
      #endif
      return id == .invalid ? nil : id.rawValue
    },
    end: { token in
      let finish = { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token)) }
      if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    })
  /// Keeps an approved session's connection through a short visit to another app (see MenuSwitchGrace).
  private let grace: MenuSwitchGrace = {
    let start = ContinuousClock.now
    return MenuSwitchGrace(
      begin: { onExpiry in
        let id = UIApplication.shared.beginBackgroundTask(withName: "PairhopSwitch") { onExpiry() }
        return id == .invalid ? nil : id.rawValue
      },
      end: { token, flush in
        let finish = { UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token)) }
        // A short delay lets the page's last message (release, mute, bye) leave first.
        if flush || !Thread.isMainThread {
          DispatchQueue.main.asyncAfter(deadline: .now() + (flush ? MenuSwitchGrace.flushSeconds : 0), execute: finish)
        } else {
          finish()
        }
      },
      schedule: { seconds, fire in
        let item = DispatchWorkItem(block: fire)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
      },
      now: { (ContinuousClock.now - start) / .seconds(1) })
  }()
  /// The app's scene, told by the home screen. A pairing that finishes while this is `.background`
  /// suspends the viewer (see syncHold).
  var scene = MenuScene.active {
    didSet {
      if scene == .background { cameraGate.background() }
      micPermission.move(to: scene == .active ? .active : scene == .background ? .background : .inactive)
      if MenuSwitchGrace.releasesControl(from: oldValue, to: scene, granted: touchControl.isGranted) {
        stopTouchControl()
      }
      if scene == .active {
        // Back too late (the timer could not run): drop the old connection, resume() rebuilds it.
        if !grace.comeBack() { suspend() }
        cancelWinddown()
        startApprovedMic()
      }
      syncLive()
    }
  }
  private var lastPairing = MenuPairingPhase.idle
  /// An approval in the background keeps the connection until the trust ack is out (see MenuApprovalWinddown).
  private var winddown = MenuApprovalWinddown()
  private var winddownTimer: Task<Void, Never>?
  /// This session began from the saved trusted invite, so its first recovery key is T itself.
  private let beganTrusted: Bool
  /// The trusted invite's link, in memory only while this session needs it. Never logged.
  private var trustedLink: String?
  private var everApproved = false
  var awaitingSavedMac: Bool {
    MenuTrust.awaitingSavedMac(beganTrusted: beganTrusted, everApproved: everApproved)
  }
  /// The trust key this session already holds (saved, or the same Mac's saved one). Nil if none or the save failed.
  private var savedTrustKey: String?
  /// The key whose Replace question was answered Keep on this session.
  private var declinedTrust: String?
  /// The key a confirmed Replace is saving right now (Face ID read, then the save). The Mac repeats
  /// its welcome meanwhile, and that must not raise the question again.
  private var replacingKey: String?
  /// True once the current connection is a resume. The trusted confirmation is first-connection only.
  private var connectionResumed = false
  /// Bumped whenever the connection changes (suspend, reconnect, interruption, close).
  private var connectionGeneration = 0
  private var pendingGeneration = 0
  /// The person pressed Connect with the code from the Mac menu; the page is checking it. Never holds the code.
  @Published private(set) var codeSubmitted = false {
    didSet { syncLive() }
  }
  /// The page reported it sent the code to the Mac. A session ending after this and before approval means a wrong code.
  private var codeOut = false
  /// A code submitted before the page finished loading, passed on at once when it has. Cleared as soon as it is handed over.
  private var pendingCode: String?
  private var pageLoaded = false
  /// A trusted Mac is saved, so ending this session still lets the phone reconnect with one tap
  /// (Start session on home). Always decided by MenuTrust.canReconnect, see refreshReconnect().
  @Published private(set) var canReconnect = false
  /// This session saw the trusted Mac delete or forget the phone.
  private var trustDeleted = false
  /// The Mac's cleaned name and route for this connection, held until this session is known to be on the trusted Mac.
  private var reportedName: String?
  private var reportedRoute: MenuRoute?
  /// True once this connection has written its details, so later writes keep a route learned in it.
  private var connectionRecorded = false
  /// A different Mac is already trusted. The screen asks before replacing it.
  @Published private(set) var pendingTrust: MenuInvite?
  /// A short, plain notice for the screen to show once.
  @Published var trustNotice: String?

  private final class Messages: NSObject, WKScriptMessageHandler {
    weak var viewer: MenuViewer?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let viewer, message.webView === viewer.webView, message.frameInfo.isMainFrame,
        let body = message.body as? [String: Any], let kind = body["kind"] as? String
      else { return }
      viewer.receive(kind, body["value"] as? String)
    }
  }

  init(_ invite: MenuInvite, restoring: Bool = false, trusted: Bool = false, startWithMic: Bool = false) {
    self.invite = restoring ? nil : invite
    recovery = restoring ? invite : nil
    beganTrusted = restoring && trusted
    micOnFirstFrame.arm(beganTrusted && startWithMic)
    trustedLink = beganTrusted ? invite.link : nil
    super.init()
    micPermission.move(to: .active)
    // Every session, restored or from a fresh QR, can come back with Start session whenever a trusted Mac is saved.
    refreshReconnect()
    // Only a restored, approved session can stay paused across launches.
    if !restoring || trusted { setPaused(false) }
  }

  /// canReconnect is true whenever a trusted Mac is saved, whatever this session did. Causes of a false
  /// value before: init only set it for restored sessions, storeTrust only after a save, and a Keep
  /// current answer, ending before answering, a failed Replace, or a close on another mailbox never set it.
  private func refreshReconnect() {
    canReconnect = MenuTrust.canReconnect(
      savedTrusted: Vault.hasTrusted(), holdsKey: savedTrustKey != nil, trustDeleted: trustDeleted)
  }

  /// The screen text for a failure. Decided with the freshest canReconnect, and only a first pairing in
  /// flight (no recovery key yet) keeps the scan wording while a trusted Mac is saved.
  private func failureText(_ kind: MenuNotice) -> String {
    refreshReconnect()
    return MenuTrust.message(kind, canReconnect: canReconnect, pairing: recovery == nil)
  }

  /// Name, last connection and route of the trusted Mac. Display only: nothing here reads back into a
  /// trust, reconnect or ack decision. Only a session on the trusted Mac may write it.
  private func recordTrustedDetails() {
    guard everApproved,
      MenuTrustedName.mayRecord(beganTrusted: beganTrusted, holdsSavedKey: savedTrustKey != nil),
      let link = trustedLink, let id = MenuInvite(link)?.id
    else { return }
    // Only while that trusted id is still the saved one, so close() after Forget or a forgotten close writes nothing.
    let wrote = MenuTrustedName.recordSession(
      name: reportedName, time: .now, route: reportedRoute, trustedID: id, savedID: Vault.trustedID(),
      trustDeleted: trustDeleted, newConnection: !connectionRecorded)
    if wrote { connectionRecorded = true }
  }

  /// How long a reconnect keeps trying. A trusted wake that never gets an answer gives up sooner
  /// and says the Mac isn't reachable.
  private var reconnectWindow: Int { awaitingSavedMac ? MenuTrust.wakeSeconds : 120 }

  /// Where the pairing stands, for the scene handler and the background task. Only a first
  /// pairing counts (connecting, digits on screen); a resume or an approved session is idle or approved.
  var pairingPhase: MenuPairingPhase {
    if closed { return .idle }
    switch phase {
    case .connecting: return active && recovery == nil ? .connecting : .idle
    case .verify: return active ? .verifying : .idle
    case .approved: return .approved
    case .failed: return .failed
    case .reconnecting, .waiting: return .idle
    }
  }

  private func syncHold() {
    let now = pairingPhase
    let before = lastPairing
    lastPairing = now
    if closed { cancelWinddown() }
    switch MenuPairingLifecycle.afterPairingChange(scene: scene, from: before, to: now) {
    case .none: break
    case .suspendNow:
      // Deferred, because this runs inside the phase change that is still being handled.
      Task { @MainActor [weak self] in
        guard let self, self.scene == .background, !self.closed else { return }
        self.suspend()
      }
    case .suspendAfterTrust:
      run(winddown.approved(scene: scene))
    }
    hold.pairing(MenuPairingLifecycle.holdPhase(pairing: now, winddownHolding: winddown.holding))
    let pairingEnded = (before == .connecting || before == .verifying) && now != .connecting && now != .verifying
    if pairingEnded { awayDuringPairing = false }
  }

  private func run(_ action: MenuApprovalWinddown.Action) {
    switch action {
    case .none: break
    case .startCap(let seconds), .startFlush(let seconds):
      winddownTimer?.cancel()
      winddownTimer = Task { @MainActor [weak self] in
        try? await Task.sleep(for: .seconds(seconds))
        guard !Task.isCancelled, let self else { return }
        self.run(self.winddown.timerFired())
      }
    case .suspendNow:
      winddownTimer?.cancel()
      winddownTimer = nil
      if scene == .background, !closed { suspend() }
      // suspend() resets the winddown and releases the background task; do it even if it did not run.
      cancelWinddown()
    }
  }

  /// The approval no longer waits for its trust ack (app back, closed, suspended). Release the task.
  private func cancelWinddown() {
    winddownTimer?.cancel()
    winddownTimer = nil
    winddown.reset()
    hold.pairing(pairingPhase)
  }

  /// The app left the foreground. Remember it if a pairing was waiting for its code.
  func noteAway() {
    let p = pairingPhase
    if p == .connecting || p == .verifying {
      awayDuringPairing = true
      #if DEBUG
        menuTrace("left the app while pairing, background time remaining \(UIApplication.shared.backgroundTimeRemaining)s")
      #endif
    }
  }

  /// A first join is waiting for the code from the Mac menu (shown while connecting in parallel). A legacy
  /// helper's `verify` moves the phase on to the digits screen, which ends this.
  var showsCodeEntry: Bool {
    var connecting = false
    if case .connecting = phase { connecting = true }
    return MenuCodeEntry.showsField(
      closed: closed, resumed: connectionResumed, hasRecovery: recovery != nil, connecting: connecting)
  }

  /// The deadline now covers a first join waiting on the Mac, not the person typing.
  private var entryStage: MenuCodeEntry.Stage {
    guard showsCodeEntry else { return .connecting }
    return codeOut ? .codeSent : .fieldShowing
  }

  /// Return or Connect with the code. One attempt per QR; the page sends it once the Mac asks.
  func submitCode(_ typed: String) {
    guard showsCodeEntry, MenuCodeEntry.canSubmit(typed, alreadySent: codeSubmitted),
      let code = MenuCodeEntry.submission(typed)
    else { return }
    codeSubmitted = true
    if pageLoaded { pass(code) } else { pendingCode = code }
  }

  private func pass(_ code: String) {
    guard let view = webView else { return }
    let generation = connectionGeneration
    Task { @MainActor [weak self, weak view] in
      let result: Any?
      do {
        result = try await view?.callAsyncJavaScript(
          "return sendCode(code)", arguments: ["code": code], in: nil, contentWorld: .page)
      } catch {
        guard let self, generation == self.connectionGeneration, !self.closed else { return }
        #if DEBUG
          menuTrace("could not hand the code to the page")
        #endif
        return self.interrupted("Could not send the code. Scan a fresh QR.", lost: true)
      }
      guard let self, generation == self.connectionGeneration, !self.closed else { return }
      // False means the page refused it (a legacy verify won, or the session is over). Let the person try again
      // only while the field is still the screen.
      if (result as? Bool) != true, self.showsCodeEntry { self.codeSubmitted = false }
    }
  }

  private var approvalSource: MenuCodeEntry.ApprovalFrom {
    switch phase {
    case .connecting: return .connecting
    case .verify: return .verify
    default: return .reconnecting
    }
  }

  private func clearCodeEntry() {
    codeSubmitted = false
    codeOut = false
    pendingCode = nil
  }

  /// True once the Mac approved this phone, so it can reconnect without a scan.
  var canPause: Bool { recovery != nil && !closed }

  func pause() {
    guard canPause, !paused else { return }
    suspend()
    setPaused(true)
  }

  func unpause() {
    guard paused, !closed else { return }
    setPaused(false)
    resume()
  }

  private func setPaused(_ on: Bool) {
    paused = on
    if on { UserDefaults.standard.set(true, forKey: Self.pausedKey) }
    else { UserDefaults.standard.removeObject(forKey: Self.pausedKey) }
  }

  func resume() {
    #if DEBUG
      menuTrace("resume closed=\(closed) active=\(active)")
    #endif
    guard !closed, !active, !paused else { return }
    active = true
    if recovery != nil {
      reconnectUntil = .now + .seconds(reconnectWindow)
      failures = 0
      reconnect()
    } else if let invite {
      begin(invite, resuming: false)
    }
  }

  func retryNow() {
    guard active, !closed, recovery != nil else { return }
    reconnectUntil = .now + .seconds(reconnectWindow)
    failures = 0
    reconnect()
  }

  /// The app went to the background. An approved session keeps its connection for a moment, so
  /// approving Control in a remote desktop app, or a quick switch, needs no reconnect. A pending
  /// Control request stays pending. Anything else suspends at once.
  func enterBackground() {
    var approved = false
    if case .approved = phase { approved = true }
    if MenuSwitchGrace.eligible(active: active, closed: closed, approved: approved, resumable: recovery != nil),
      grace.leave(onTimeout: { [weak self] in self?.suspend() })
    {
      micOnFirstFrame.cancel()
      return
    }
    suspend()
  }

  func suspend() {
    #if DEBUG
      menuTrace("suspend")
    #endif
    grace.cancel()
    active = false
    micOnFirstFrame.cancel()
    cancelWinddown()
    stopAttempt()
    if recovery != nil { phase = .reconnecting }
  }

  private func begin(_ invite: MenuInvite, resuming: Bool) {
    guard active, !closed else { return }
    guard let document else { return fail("The viewer is missing from this build.") }
    self.invite = invite
    connectionResumed = resuming
    reportedRoute = nil
    connectionRecorded = false
    // A new pairing starts clean. Only a first pairing tracks leaving the app.
    if !resuming { awayDuringPairing = false }
    phase = resuming ? .reconnecting : .connecting
    pageLoaded = false
    clearCodeEntry()
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let messages = Messages()
    messages.viewer = self
    config.userContentController.add(messages, name: "menuViewer")
    let view = WKWebView(frame: .zero, configuration: config)
    view.navigationDelegate = self
    view.isUserInteractionEnabled = false
    webView = view
    let stage = resuming ? MenuCodeEntry.Stage.connecting : .fieldShowing
    let base = attemptSeconds(resuming ? 35 : 45)
    arm(MenuCodeEntry.deadlineSeconds(stage: stage, base: base), MenuCodeEntry.timeoutText(
      stage: stage,
      fallback: "Your Mac didn’t answer. Open the Pairhop menu, keep it open and scan the new QR."))
    view.loadFileURL(document, allowingReadAccessTo: document)
    // A resume joins while the viewer loads. A first pairing joins once it has finished.
    if resuming { startJoin(invite, view: view, resuming: true) }
  }

  /// A trusted wake that was never answered gives up when the reconnect window ends, not a
  /// whole attempt later.
  private func attemptSeconds(_ base: Int) -> Int {
    guard beganTrusted, !everApproved, let until = reconnectUntil else { return base }
    return MenuTrust.savedBudget(remaining: (until - .now) / .seconds(1), answered: false) ?? 10
  }

  private func arm(_ seconds: Int, _ message: String) {
    deadline?.cancel()
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled, let self else { return }
      // Decided before interrupted()/fail(), which end the pairing and clear the away flag.
      self.interrupted(MenuPairingLifecycle.deadlineMessage(
        pairing: self.pairingPhase, wasAway: self.awayDuringPairing, fallback: message))
    }
  }

  private func reconnect() {
    guard active, !closed, let recovery else { return }
    stopAttempt()
    guard let until = reconnectUntil, MenuTrust.savedBudget(remaining: (until - .now) / .seconds(1), answered: false) != nil else {
      if awaitingSavedMac { return fail(MenuTrust.unreachableMessage) }
      phase = .waiting
      return
    }
    phase = .reconnecting
    fastRetry.attempt(savedStart: awaitingSavedMac)
    let delay = failures == 0 ? 0 : min(12, 1 << min(failures - 1, 4))
    #if DEBUG
      menuTrace("reconnect in \(delay)s")
    #endif
    retry = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay))
        try Task.checkCancellation()
        guard MenuTrust.savedBudget(remaining: (until - .now) / .seconds(1), answered: false) != nil else { self?.reconnect(); return }
        let invite = try await MenuSignaling(invite: recovery).wake(until: until)
        try Task.checkCancellation()
        self?.begin(invite, resuming: true)
      } catch MenuPairError.ended(let close) {
        if !Task.isCancelled { self?.mailboxEnded(recovery, close: close) }
      } catch {
        if !Task.isCancelled { self?.interrupted("Could not reconnect.") }
      }
    }
  }

  /// The wake saw close=end or close=forgot. On the trusted mailbox that means the Mac forgot this phone.
  private func mailboxEnded(_ mailbox: MenuInvite, close: String) {
    let onTrusted = trustedLink.map { mailbox.link == $0 } ?? false
    let handling = MenuTrust.handleClose(close, mailboxIsTrusted: onTrusted)
    if handling.deleteTrusted {
      Vault.clearTrusted()
      trustDeleted = true
      savedTrustKey = nil
      canReconnect = false
    }
    if let message = handling.message {
      // Fail first: close() compares against T and must never revoke the T mailbox.
      fail(message)
      trustedLink = nil
      savedTrustKey = nil
      return
    }
    fail(macEndedMessage)
  }

  private var macEndedMessage: String {
    refreshReconnect()
    return MenuTrust.macEndedMessage(canReconnect: canReconnect)
  }

  /// First, code-approved connection only: keep the Mac's trust key so the next connect is one tap.
  /// The Mac may repeat the welcome, so a key already held is only acknowledged again.
  private func storeTrust(_ value: String?) {
    guard !beganTrusted, let recovery else { return }
    switch MenuTrust.onWelcome(trust: value, resumed: connectionResumed, savedKey: savedTrustKey) {
    case .ignore: return
    case .resendAck:
      confirmTrusted(saved: true)
      return
    case .save: break
    }
    guard let value, MenuTrust.shouldStore(welcomeTrust: value, alreadySaved: false),
      let trusted = MenuTrust.invite(trust: value, origin: recovery.origin)
    else { return }
    // A Replace question is already open, or was answered Keep, for this key: do not ask again.
    guard MenuTrust.shouldAskReplace(
      welcomeKey: value, questionOpen: pendingTrust != nil, replacingKey: replacingKey, declinedKey: declinedTrust)
    else { return }
    if Vault.hasTrusted() {
      if !MenuTrust.needsReplaceConfirmation(savedID: Vault.trustedID() ?? "?", newID: trusted.id) {
        // The same Mac again: its saved key already works, nothing to write. Still confirm, so
        // the Mac saves the same key again.
        trustedLink = trusted.link
        savedTrustKey = value
        refreshReconnect()
        recordTrustedDetails()
        confirmTrusted(saved: true)
      } else {
        // Valid only while this code-approved connection stays live (see stopAttempt).
        pendingGeneration = connectionGeneration
        pendingTrust = trusted
      }
      return
    }
    persistTrust(trusted)
  }

  /// `{"type":"trusted"}` after the key is held on the phone, and again for each repeated welcome
  /// (the page caps the resends). Never after a failed save or on a resume.
  private func confirmTrusted(saved: Bool) {
    guard MenuTrust.shouldSendTrusted(welcomeCarriedTrust: true, resumed: connectionResumed, saved: saved),
      !closed
    else { return }
    webView?.evaluateJavaScript("confirmTrusted()", completionHandler: nil)
    // Approved while away: the ack is out, so suspend after it has had a moment to flush.
    run(winddown.trustAckSent())
  }

  @discardableResult
  private func persistTrust(_ trusted: MenuInvite, context: LAContext? = nil) -> Bool {
    do {
      try Vault.saveTrusted(trusted, context: context)
      trustedLink = trusted.link
      savedTrustKey = trusted.link.components(separatedBy: "#pocket=").last
      pendingTrust = nil
      refreshReconnect()
      recordTrustedDetails()
      confirmTrusted(saved: true)
      return true
    } catch {
      refreshReconnect()
      trustNotice = MenuTrust.saveFailedMessage
      #if DEBUG
        menuTrace("could not save the trusted Mac")
      #endif
      return false
    }
  }

  /// The user agreed to replace the trusted Mac. Order: save the new key, confirm it to the Mac,
  /// and only then tell the old Mac to forget this phone (best effort). It only goes ahead while
  /// the original code-approved connection is still live; otherwise the old key stays untouched.
  func replaceTrust() {
    guard let trusted = pendingTrust else { return }
    pendingTrust = nil
    let key = trusted.link.components(separatedBy: "#pocket=").last
    replacingKey = key
    let generation = pendingGeneration
    func stillValid(_ viewer: MenuViewer) -> Bool {
      MenuTrust.replaceStillValid(
        pendingGeneration: generation, currentGeneration: viewer.connectionGeneration,
        closed: viewer.closed, resumed: viewer.connectionResumed)
    }
    Task { @MainActor [weak self] in
      // The key is held (savedTrustKey) or the Replace is over, so repeat welcomes are handled normally again.
      defer { if self?.replacingKey == key { self?.replacingKey = nil } }
      // One authenticated context for the read and the swap's rename, so Face ID is asked once.
      let context = LAContext()
      let result = await Task.detached { Vault.readTrusted(reason: "Replace your trusted Mac", context: context) }.value
      var old: MenuInvite?
      switch result {
      case .cancelled: return
      case .found(let invite): old = invite
      case .missing, .failed: break
      }
      // Face ID can take a while. Check again that nothing changed under us.
      guard let self, stillValid(self) else { return }
      guard self.persistTrust(trusted, context: context) else { return }
      if let old, old.id != trusted.id { await MenuSignaling(invite: old).revoke() }
    }
  }

  func keepTrust() {
    declinedTrust = pendingTrust?.link.components(separatedBy: "#pocket=").last
    pendingTrust = nil
    // The saved Mac still works: Keep current never turns reconnect off.
    refreshReconnect()
  }

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    action.targetFrame?.isMainFrame == true && action.request.url == document ? .allow : .cancel
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    #if DEBUG
      menuTrace("viewer loaded")
    #endif
    if webView === self.webView, active, !closed {
      pageLoaded = true
      if let code = pendingCode {
        pendingCode = nil
        pass(code)
      }
    }
    if let invite { startJoin(invite, view: webView, resuming: recovery != nil) }
  }

  private func startJoin(_ invite: MenuInvite, view webView: WKWebView, resuming: Bool) {
    guard active, !closed, webView === self.webView, attempt == nil else { return }
    let savedMac = awaitingSavedMac
    attempt = Task { [weak self, weak webView] in
      do {
        let fast = try await MenuSignaling(invite: invite).join(resuming: resuming, onHello: {
          try Task.checkCancellation()
          guard let self, let webView, webView === self.webView else { throw CancellationError() }
          if savedMac, let until = self.reconnectUntil,
            let seconds = MenuTrust.savedBudget(remaining: (until - .now) / .seconds(1), answered: true)
          {
            self.arm(seconds, MenuTrust.unreachableMessage)
          }
        }, fastRetry: { offer in
          guard let self, let webView, webView === self.webView else { return false }
          return self.fastRetry.optsIn(
            offered: offer.fastRetry, resuming: resuming,
            remaining: self.reconnectUntil.map { ($0 - .now) / .seconds(1) })
        }) { offer in
          guard let self, let webView else { throw CancellationError() }
          if resuming { try await self.waitForPage(webView) }
          return try await self.answer(offer, view: webView, resuming: resuming)
        }
        try Task.checkCancellation()
        _ = try await webView?.callAsyncJavaScript(
          "answerSent(fast)", arguments: ["fast": fast], in: nil, contentWorld: .page)
      } catch {
        #if DEBUG
          menuTrace("join failed: \(String(describing: error))")
        #endif
        guard !Task.isCancelled else { return }
        let known = error as? MenuPairError
        self?.interrupted(known?.errorDescription ?? self?.failureText(.couldNotConnect) ?? MenuTrust.message(.couldNotConnect, canReconnect: false, pairing: true),
          lost: true, error: known)
      }
    }
  }

  /// A resume's offer can arrive before its page has loaded. Stop, suspend or a new view ends the wait.
  private func waitForPage(_ view: WKWebView) async throws {
    while true {
      try Task.checkCancellation()
      guard active, !closed, view === webView else { throw CancellationError() }
      if pageLoaded { return }
      try await Task.sleep(for: .milliseconds(20))
    }
  }

  private func answer(_ offer: MenuOffer, view: WKWebView, resuming: Bool) async throws -> MenuDescription {
    let ice = offer.iceServers?.map(\.configuration) ?? [
      ["urls": ["stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"]]
    ]
    let response = try await view.callAsyncJavaScript(
      "return await answerOffer(offer, ice, resuming)", arguments: [
        "offer": ["type": offer.offer.type, "sdp": offer.offer.sdp], "ice": ice, "resuming": resuming,
      ], in: nil, contentWorld: .page)
    guard let object = response as? [String: String], let type = object["type"],
      let sdp = object["sdp"]
    else { throw MenuPairError.invalid }
    return MenuDescription(type: type, sdp: sdp)
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    if webView === self.webView { interrupted("Could not start the screen viewer.") }
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    if webView === self.webView { interrupted("Could not start the screen viewer.") }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    if webView === self.webView { interrupted(failureText(.viewerClosed), lost: true) }
  }

  private func receive(_ kind: String, _ value: String?) {
    #if DEBUG
      menuTrace("js \(kind) \(kind == "ended" ? value ?? "" : "")")
    #endif
    guard active, !closed else { return }
    switch (kind, phase) {
    case ("verify", .connecting):
      guard let value, value.range(of: "^[0-9]{6}$", options: .regularExpression) != nil else { return }
      // A build 8 to 10 helper sends `verify` even to a phone that declared entry: show today's digits and
      // drop anything typed. The page has already dropped its copy and will never send it.
      let handling = MenuCodeEntry.onVerify(declaredEntry: !connectionResumed)
      if handling.discardTypedCode { clearCodeEntry() }
      guard handling.showDigits else { return }
      phase = .verify(value)
      // The Mac waits 90 s from `verify phone`; stay up a little longer so its own answer wins.
      arm(MenuTrust.digitWaitSeconds, "The code wasn’t entered on your Mac in time. Scan the new QR.")
    case ("codeSent", .connecting):
      codeOut = true
      arm(MenuCodeEntry.deadlineSeconds(stage: .codeSent, base: 45), MenuCodeEntry.timeoutMessage)
    case ("approved", .verify), ("approved", .reconnecting), ("approved", .connecting):
      // Entry flow: the Mac approves straight after the code, with no verify. Only once the page sent it.
      if !MenuCodeEntry.acceptsApproval(from: approvalSource, codeSent: codeOut) { return }
      clearCodeEntry()
      let updated = value.flatMap { invite?.rekey($0) }
      if recovery != nil && updated == nil {
        return interrupted("The Mac could not renew the session.")
      }
      if let updated {
        // Save before the first ping acknowledges the Mac's key rotation.
        do { try Vault.saveRecovery(updated) } catch { Vault.clearRecovery() }
        recovery = updated
        fastRetry.welcomed()
      }
      invite = nil
      everApproved = true
      recordTrustedDetails()
      deadline?.cancel()
      deadline = nil
      failures = 0
      reconnectUntil = nil
      phase = .approved
      if display > 0 {
        webView?.evaluateJavaScript("selected = \(display)", completionHandler: nil)
      }
      webView?.evaluateJavaScript("beginViewing()", completionHandler: nil)
    case ("name", .approved):
      // Display only. Cleaned here; empty means missing. A session not on the trusted Mac never saves it.
      reportedName = MenuNames.clean(value)
      recordTrustedDetails()
    case ("route", .approved):
      reportedRoute = MenuRoute(report: value)
      recordTrustedDetails()
    case ("trust", .approved):
      storeTrust(value)
    case ("capabilities", .verify), ("capabilities", .reconnecting), ("capabilities", .connecting):
      if !MenuCodeEntry.acceptsApproval(from: approvalSource, codeSent: codeOut) { return }
      guard let data = value?.data(using: .utf8),
        let offered = try? JSONDecoder().decode(MenuCapabilities.self, from: data),
        (1...16).contains(offered.count)
      else { return fail(failureText(.unverified)) }
      capabilities = offered
      if display >= offered.count { display = 0 }
    case ("touch", .approved):
      switch value {
      case "ready": touchControlAvailable = true
      case "on" where touchControl == .requesting: touchControl = .granted
      case "on" where touchControl == .viewOnly:
        webView?.evaluateJavaScript("touchMode(false)", completionHandler: nil)
      case "off": touchControl = .viewOnly
      default: break
      }
    case ("muted", .approved):
      if talking || startingMic { stopTalking(verify: false, notice: nil) }
    case ("level", .approved):
      guard talking, let value, let peak = Int(value) else { return }
      lastLevel = .now
      level = min(1, Double(peak) / 6400)
    case ("skydive", .approved):
      guard capabilities.sync, let value else { return }
      let parts = value.split(separator: " ", omittingEmptySubsequences: false)
      let state = parts.first.map(String.init) ?? ""
      let id = parts.count > 1 ? String(parts[1]) : ""
      if state == "listening", talking, pendingStop.isEmpty {
        statusTimer?.cancel()
        talk = .listening
      } else if !talking, !pendingStop.isEmpty, id == pendingStop {
        pendingStop = ""
        statusTimer?.cancel()
        talk = state == "stopped" ? .off : .notice("Check Skydive on your Mac. It may still be listening.")
      }
    case ("frame", .approved):
      guard let value, value.utf8.count <= 2_796_204, let bytes = Data(base64Encoded: value),
        let frame = UIImage(data: bytes)
      else { return fail("Could not read the shared screen.") }
      #if DEBUG
        if image?.size != frame.size { menuTrace("frame size \(Int(frame.size.width))x\(Int(frame.size.height))") }
      #endif
      image = frame
      webView?.evaluateJavaScript("frameDisplayed()", completionHandler: nil)
      if micOnFirstFrame.take() {
        if capabilities.voice { requestMic() }
      }
    case ("ended", _):
      switch value {
      case "screen":
        fail(failureText(.noScreenRecording))
      case "audio":
        fail("Your Mac couldn’t play the phone’s audio. Check the microphone setup in Pairhop.")
      case "host":
        if recovery != nil {
          fail(macEndedMessage)
        } else if let wrong = MenuCodeEntry.endedMessage(codeSent: codeOut, approved: everApproved, reason: "host") {
          fail(wrong)
        } else {
          fail(MenuPairingLifecycle.endedMessage(reason: "host", pairing: .verifying, wasAway: awayDuringPairing)
            ?? MenuPairingLifecycle.didntApproveMessage)
        }
      case "protocol":
        fail(failureText(.unverified))
      default:
        // The Mac closes right after a rejected code, so "host" can be lost.
        // Decided before fail(), which ends the pairing and clears the away flag.
        if let said = MenuPairingLifecycle.endedMessage(
          reason: value, pairing: pairingPhase, wasAway: awayDuringPairing)
        {
          fail(said)
        } else if case .verify = phase {
          fail(MenuPairingLifecycle.didntApproveMessage)
        } else {
          interrupted(failureText(.connectionEnded), lost: true)
        }
      }
    default: break
    }
  }

  /// `lost`: the connection itself went away (not a deadline or a Mac decision). While the app was
  /// away during pairing, that says so instead of blaming an expired code.
  private func interrupted(_ message: String, lost: Bool = false, error: MenuPairError? = nil) {
    #if DEBUG
      menuTrace("interrupted: \(message) failures=\(self.failures)")
    #endif
    guard active, !closed else { return }
    // Lost while away: no reconnecting in the background. resume() retries on return.
    if grace.isHolding { return suspend() }
    guard recovery != nil else {
      guard lost else { return fail(message) }
      let said = MenuPairingLifecycle.lossMessage(
        pairing: pairingPhase, wasAway: awayDuringPairing, error: error)
      return fail(said ?? message)
    }
    if reconnectUntil == nil { reconnectUntil = .now + .seconds(reconnectWindow) }
    failures += 1
    reconnect()
  }

  private func fail(_ message: String) {
    close()
    phase = .failed(message)
  }

  private func stopAttempt(leaving: Bool = false) {
    #if DEBUG
      menuTrace("stopAttempt leaving=\(leaving)")
    #endif
    // A new connection or a stop cancels any pending Replace: it can no longer be confirmed.
    stopTouchControl()
    touchControlAvailable = false
    connectionGeneration += 1
    pendingTrust = nil
    pageLoaded = false
    clearCodeEntry()
    endVoice()
    endCamera(notice: nil, tellMac: true)
    if case .notice = talk {} else { talk = .off }
    pendingStop = ""
    statusTimer?.cancel()
    retry?.cancel()
    retry = nil
    attempt?.cancel()
    attempt = nil
    deadline?.cancel()
    deadline = nil
    image = nil
    guard let view = webView else { return }
    webView = nil
    view.configuration.userContentController.removeScriptMessageHandler(forName: "menuViewer")
    view.navigationDelegate = nil
    Task {
      _ = try? await view.callAsyncJavaScript(
        leaving ? "leave()" : "close()", arguments: [:], in: nil, contentWorld: .page)
      if leaving { try? await Task.sleep(for: .milliseconds(450)) }
      view.stopLoading()
    }
  }

  // MARK: Touch control

  func toggleTouchControl() {
    guard active, case .approved = phase, image != nil, touchControlAvailable else { return }
    if touchControl == .viewOnly {
      touchControl = .requesting
      webView?.evaluateJavaScript("touchMode(true)", completionHandler: nil)
    } else {
      stopTouchControl()
    }
  }

  func stopTouchControl() {
    guard touchControl != .viewOnly else { return }
    touchControl = .viewOnly
    webView?.evaluateJavaScript("touchMode(false)", completionHandler: nil)
  }

  private var canSendTouch: Bool {
    guard active, scene == .active, case .approved = phase, image != nil else { return false }
    return touchControl.isGranted
  }

  func sendTouch(_ action: TouchAction) {
    guard canSendTouch else { return }
    let isMove: Bool
    if case .move = action { isMove = true } else { isMove = false }
    pacer.offer(action.command(display: display), isMove: isMove, now: ProcessInfo.processInfo.systemUptime)
    pumpTouch()
  }

  func cancelTouchMove() { pacer.cancelMove() }

  private func pumpTouch() {
    pacerTimer?.cancel()
    // Checked again after every wait, so nothing stale goes out later.
    guard canSendTouch else { return pacer.clear() }
    let now = ProcessInfo.processInfo.systemUptime
    if let command = pacer.take(now: now) {
      webView?.callAsyncJavaScript("touchCommand(command)", arguments: ["command": command],
        in: nil, in: .page, completionHandler: nil)
    }
    guard let wait = pacer.wait(now: now) else { return }
    pacerTimer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(wait))
      guard !Task.isCancelled else { return }
      self?.pumpTouch()
    }
  }

  // MARK: Display picker

  func setScreenDetail(_ enabled: Bool) {
    guard case .approved = phase else { return }
    webView?.evaluateJavaScript(enabled ? "setScreenDetail(true)" : "setScreenDetail(false)",
      completionHandler: nil)
  }

  func selectDisplay(_ index: Int) {
    guard case .approved = phase, index != display, (0..<capabilities.count).contains(index) else { return }
    stopTouchControl()
    display = index
    webView?.callAsyncJavaScript(
      "selectDisplay(index)", arguments: ["index": index], in: nil, in: .page, completionHandler: nil)
  }

  // MARK: Talk to Skydive

  func toggleTalk() {
    if talking { return stopTalking(verify: true) }
    requestMic()
  }

  // The permission dialog can briefly make the scene inactive. Preserve only
  // that request. Live capture and any in-flight JS turn stop immediately.
  func stopForSceneChange() {
    if scene == .inactive && startingMic && micStart == nil { return }
    stopTalking()
  }

  private func requestMic() {
    guard !startingMic, !talking, talk != .stopping, scene == .active, active,
      case .approved = phase, image != nil, capabilities.voice,
      let token = micPermission.request(bluetoothOnly: false) else { return }
    startingMic = true
    Task {
      let allowed = await AVAudioApplication.requestRecordPermission()
      switch micPermission.resolve(token, allowed: allowed) {
      case .ignored: break
      case .denied:
        startingMic = false
        talk = .notice("Allow microphone access for Pairhop in iPhone Settings.")
      case .granted: startApprovedMic()
      }
    }
  }

  private func startApprovedMic() {
    guard startingMic, micStart == nil, scene == .active, active, case .approved = phase,
      let view = webView, micPermission.takeApprovedInput() != nil else { return }
    let token = UUID()
    micStart = token
    Task { await beginAudio(view, token: token) }
  }

  private func beginAudio(_ view: WKWebView, token: UUID) async {
    guard micStart == token else { return }
    defer {
      if micStart == token { micStart = nil; startingMic = false }
    }
    turn = capabilities.meter ? String(UInt32.random(in: 1...UInt32.max)) : ""
    pendingStop = ""
    let started = try? await view.callAsyncJavaScript(
      "return startMic(id)", arguments: ["id": turn], in: nil, contentWorld: .page)
    guard micStart == token, view === webView, active, scene == .active, case .approved = phase else { return }
    guard (started as? Bool) == true else {
      view.evaluateJavaScript("stopMic(null)", completionHandler: nil)
      talk = .notice("The mic couldn’t start. Tap the mic to try again.")
      return
    }
    let audioTurn = turn
    let v = Voice()
    voice = v
    do {
      try v.start(frameBytes: 960) { [weak self] data, done in
        let packet = data.base64EncodedString()
        Task { @MainActor in
          guard let self, self.voice === v, let view = self.webView else { return done() }
          view.callAsyncJavaScript(
            "return sendAudio(packet, id)", arguments: ["packet": packet, "id": audioTurn], in: nil, in: .page
          ) { result in
            done()
            if self.voice === v, case .success(let sent) = result, (sent as? Bool) == true {
              self.lastAudio = .now
            }
          }
        }
      }
    } catch {
      v.stop()
      voice = nil
      webView?.evaluateJavaScript("stopMic(null)", completionHandler: nil)
      talk = .notice("Microphone unavailable.")
      return
    }
    talking = true
    camera?.setMicOn(true)
    level = 0
    lastLevel = .now
    lastAudio = .now
    if capabilities.sync { awaitStatus(.starting) } else { talk = .off }
    watchdog = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .milliseconds(250))
        guard let self, self.talking else { return }
        if self.lastLevel.duration(to: .now) > .milliseconds(450) { self.level = 0 }
        if self.lastAudio.duration(to: .now) > .milliseconds(1800) {
          return self.stopTalking(verify: false, notice: "The microphone stopped. Tap the mic to try again.")
        }
        if self.capabilities.meter, self.lastLevel.duration(to: .now) > .milliseconds(2600) {
          return self.stopTalking(
            verify: false, notice: "Audio stopped reaching your Mac. Tap the mic to try again.")
        }
      }
    }
  }

  /// Turns the phone microphone off. `verify` also asks the Mac to confirm
  /// that Skydive stopped listening, when the Mac supports it.
  func stopTalking(verify: Bool = false, notice: String? = nil) {
    micOnFirstFrame.cancel()
    let wasTalking = talking || micStart != nil
    endVoice()
    guard case .approved = phase, webView != nil else { return }
    if verify, capabilities.sync {
      pendingStop = String(UInt32.random(in: 1...UInt32.max))
      webView?.evaluateJavaScript("stopMic(\"\(pendingStop)\")")
      awaitStatus(.stopping)
    } else {
      if wasTalking { webView?.evaluateJavaScript("stopMic(null)") }
      statusTimer?.cancel()
      talk = notice.map(TalkState.notice) ?? .off
    }
  }

  private func endVoice() {
    micPermission.cancel()
    micStart = nil
    startingMic = false
    watchdog?.cancel()
    watchdog = nil
    voice?.stop()
    voice = nil
    talking = false
    camera?.setMicOn(false)
    turn = ""
    level = 0
  }

  private func awaitStatus(_ state: TalkState) {
    talk = state
    statusTimer?.cancel()
    statusTimer = Task { [weak self] in
      try? await Task.sleep(for: state == .starting ? .seconds(20) : .milliseconds(6500))
      guard !Task.isCancelled, let self, self.talk == state else { return }
      self.pendingStop = ""
      self.talk = .notice("Check Skydive on your Mac. It may not have heard the change.")
    }
  }

  // MARK: Live Activity

  /// An end is requested at once; PairhopLive holds its own background task until iOS has
  /// done it. Updates wait one turn, so a half-made state change (a reconnect tearing down)
  /// is never shown.
  private func syncLive() {
    guard liveState != nil else { return endLive() }
    guard liveSync == nil else { return }
    liveSync = Task { @MainActor [weak self] in
      guard !Task.isCancelled, let self else { return }
      self.liveSync = nil
      self.liveSlot.sync(self.liveState, foreground: self.scene == .active,
        onMute: { [weak self] in self?.muteFromActivity() },
        onEnd: { [weak self] in self?.endFromActivity() })
    }
  }

  private func endLive() {
    liveSync?.cancel()
    liveSync = nil
    liveSlot.end()
  }

  /// Nil when there is nothing running to show: closed, suspended or paused, failed, or given up.
  private var liveState: LiveState? {
    guard active, !closed else { return nil }
    var state = LiveState(owner: 0, status: "", connecting: true, micOn: talking || startingMic)
    switch phase {
    case .connecting:
      state.status = !showsCodeEntry ? "Connecting"
        : codeSubmitted ? "Checking the code" : "Enter the code from your Mac"
      // Waiting on the person, not the network.
      state.connecting = !showsCodeEntry || codeSubmitted
    case .verify:
      state.status = "Waiting for approval on your Mac"
      state.connecting = false
    case .reconnecting: state.status = "Reconnecting"
    case .approved where image == nil: state.status = "Waiting for the first screen"
    case .approved:
      state.connecting = false
      switch talk {
      // Includes the 20 s "may not have heard" warning, for as long as the screen shows it.
      case .notice(let text): state.status = text
      case .stopping: state.status = "Mic muted. Confirming with Skydive"
      case .starting where talking: state.status = "Mic on. Waiting for Skydive"
      case .listening where talking: state.status = "Skydive is listening"
      default:
        state.status = talking ? "Connected. Mic on"
          : startingMic ? "Starting mic" : "Connected. Mic muted"
      }
    case .waiting, .failed: return nil
    }
    return state
  }

  /// Mute only: an old button press must never turn the mic on.
  private func muteFromActivity() {
    guard talking || startingMic else { return }
    stopTalking(verify: talking)
  }

  private func endFromActivity() {
    if let onEndRequested { onEndRequested() } else { close() }
  }

  // MARK: Phone camera

  /// Streams the phone camera to the floating camera window on the Mac, so
  /// Skydive sees what the phone sees. Same frames as the web app sends.
  func toggleCamera() async {
    if cameraOn { return endCamera(notice: nil, tellMac: true) }
    guard case .approved = phase, !cameraBusy, webView != nil else { return }
    cameraBusy = true
    defer { cameraBusy = false }
    do {
      guard try await settleCameraPermission() else { return }
      try await startCamera(.back)
    } catch let failure as MenuCamera.Failure {
      endCamera(notice: failure.message, tellMac: false)
    } catch {
      endCamera(notice: "Couldn’t start the camera. Try again.", tellMac: false)
    }
  }

  func flipCamera() async {
    guard cameraOn, !cameraBusy, let current = camera?.position else { return }
    cameraBusy = true
    defer { cameraBusy = false }
    do {
      try await startCamera(current == .back ? .front : .back)
    } catch {
      endCamera(notice: "Couldn’t switch cameras.", tellMac: true)
    }
  }

  /// First use: asks for camera access, then gives the scene a moment to become active again.
  /// False if the app went to the background or the connection changed meanwhile.
  private func settleCameraPermission() async throws -> Bool {
    guard AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined else { return true }
    let ticket = cameraGate.ticket
    let generation = connectionGeneration
    guard await AVCaptureDevice.requestAccess(for: .video) else { throw MenuCamera.Failure.denied }
    for _ in 0..<40 where scene != .active && cameraGate.survivesPrompt(ticket) {
      try? await Task.sleep(for: .milliseconds(50))
    }
    return cameraGate.survivesPrompt(ticket) && generation == connectionGeneration
  }

  private func startCamera(_ position: AVCaptureDevice.Position) async throws {
    guard case .approved = phase, active, scene == .active, webView != nil else { return }
    let ticket = cameraGate.ticket
    let generation = connectionGeneration
    let shooter = camera ?? MenuCamera()
    shooter.setMicOn(talking)
    shooter.onFrame = { [weak self] packet, done in
      Task { @MainActor in
        guard let self, self.camera === shooter, self.scene == .active, let view = self.webView else {
          return done()
        }
        view.callAsyncJavaScript(
          "return sendPhoto(packet)", arguments: ["packet": packet], in: nil, in: .page
        ) { _ in done() }
      }
    }
    shooter.onStopped = { [weak self] in
      Task { @MainActor in
        guard let self, self.camera === shooter else { return }
        self.endCamera(notice: "The camera stopped. Tap Camera to try again.", tellMac: true)
      }
    }
    try await shooter.start(position: position)
    guard cameraGate.allows(ticket, active: scene == .active), generation == connectionGeneration,
      case .approved = phase, active, webView != nil
    else {
      if camera === shooter { endCamera(notice: nil, tellMac: true) }
      return shooter.stop()
    }
    camera = shooter
    cameraOn = true
    cameraNotice = nil
  }

  /// Camera off. `tellMac` closes the camera window on the Mac.
  func endCamera(notice: String?, tellMac: Bool) {
    cameraGate.stop()
    let was = camera != nil
    camera?.onFrame = nil
    camera?.onStopped = nil
    camera?.stop()
    camera = nil
    cameraOn = false
    if was && tellMac { webView?.evaluateJavaScript("stopPhoto()", completionHandler: nil) }
    cameraNoticeTimer?.cancel()
    cameraNotice = notice
    guard let notice else { return }
    cameraNoticeTimer = Task { [weak self] in
      try? await Task.sleep(for: .seconds(6))
      guard !Task.isCancelled, let self, self.cameraNotice == notice else { return }
      self.cameraNotice = nil
    }
  }

  func close() {
    #if DEBUG
      menuTrace("close")
    #endif
    guard !closed else { return }
    grace.cancel()
    recordTrustedDetails()
    closed = true
    setPaused(false)
    invite = nil
    if let recovery {
      Vault.clearRecovery()
      // Ending never forgets: the trusted mailbox is only revoked by "Forget this Mac".
      // trustedLink is T, so a rotated recovery key is revoked and T itself never is.
      if MenuTrust.revokeOnEnd(current: recovery.link, trusted: trustedLink) {
        Task { await MenuSignaling(invite: recovery).revoke() }
      }
    }
    recovery = nil
    stopAttempt(leaving: true)
  }
}

struct MenuEngine: UIViewRepresentable {
  let view: WKWebView

  func makeUIView(context: Context) -> WKWebView { view }
  func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct MenuScreen: View {
  @ObservedObject var viewer: MenuViewer
  let close: () -> Void
  let pairAgain: () -> Void
  @State private var fullscreen = false
  @State private var zoomTick = 0
  @State private var sheet: Sheet?
  #if DEBUG
    @MainActor private static var pauseShot = false
    @MainActor private static var tourShot = false
  #endif

  enum Sheet: String, Identifiable {
    case help, voice
    var id: String { rawValue }
  }

  var body: some View {
    Group {
      if let frame = viewer.image {
        if fullscreen { sideways(frame) } else { upright(frame) }
      } else {
        status
      }
    }
    .background(alignment: .bottomTrailing) {
      if let webView = viewer.webView {
        MenuEngine(view: webView)
          .id(ObjectIdentifier(webView))
          .frame(width: 1, height: 1)
          .accessibilityHidden(true)
          .allowsHitTesting(false)
      }
    }
    .sheet(item: $sheet) { which in
      NavigationStack {
        ScrollView { which == .help ? AnyView(helpText) : AnyView(voiceText) }
          .navigationTitle(which == .help ? "Using Pairhop" : "Set up voice on Mac")
          .navigationBarTitleDisplayMode(.inline)
          .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { sheet = nil } } }
      }.presentationDetents([.medium, .large])
    }
    // Auto-lock would background the app, dropping the session or, before
    // approval, using up the QR.
    .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    #if DEBUG
      // Simulator screenshots: "-pdshot fullscreen|camera|help|voice|pause|tour" as launch arguments.
      .task(id: viewer.image == nil) {
        guard viewer.image != nil, let i = CommandLine.arguments.firstIndex(of: "-pdshot"),
          i + 1 < CommandLine.arguments.count
        else { return }
        try? await Task.sleep(for: .seconds(1))
        switch CommandLine.arguments[i + 1] {
        case "fullscreen": fullscreen = true
        case "camera": await viewer.toggleCamera()
        case "help": sheet = .help
        case "voice": sheet = .voice
        case "tour":
          // Once per launch: Screen 2, zoom in, zoom back out.
          guard !Self.tourShot else { return }
          Self.tourShot = true
          Task {
            try? await Task.sleep(for: .seconds(2))
            menuTrace("tour screen 2")
            viewer.selectDisplay(1)
            try? await Task.sleep(for: .seconds(4))
            menuTrace("tour zoom in")
            zoomTick += 1
            try? await Task.sleep(for: .seconds(5))
            menuTrace("tour zoom out")
            zoomTick += 1
          }
        case "pause":
          // Once per launch: pause, then resume after 8 s.
          guard !Self.pauseShot else { return }
          Self.pauseShot = true
          viewer.pause()
          Task { [viewer] in
            try? await Task.sleep(for: .seconds(8))
            viewer.unpause()
          }
        default: break
        }
      }
    #endif
    .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    .alert(MenuTrust.replaceTitle, isPresented: Binding(
      get: { viewer.pendingTrust != nil }, set: { _ in })
    ) {
      Button("Replace", role: .destructive) { viewer.replaceTrust() }
      Button("Keep current", role: .cancel) { viewer.keepTrust() }
    } message: {
      Text(MenuTrust.replaceMessage)
    }
    .alert("Pairhop", isPresented: Binding(
      get: { viewer.trustNotice != nil }, set: { if !$0 { viewer.trustNotice = nil } })
    ) {
      Button("OK") { viewer.trustNotice = nil }
    } message: {
      Text(viewer.trustNotice ?? "")
    }
  }

  private static let approvePrompt = "Approve once on your Mac to start control"

  // MARK: Upright, like the web app

  private func canvas(_ frame: UIImage, zoom: Int = 0) -> some View {
    let touch: ((TouchAction) -> Void)?
    if viewer.touchControl.isGranted {
      touch = { action in viewer.sendTouch(action) }
    } else {
      touch = nil
    }
    return RemoteCanvas(frame: frame, zoomTick: zoom, screen: viewer.display,
      onDetail: viewer.setScreenDetail, onTouch: touch, onMove: { point in
        if let point { viewer.sendTouch(.move(point)) } else { viewer.cancelTouchMove() }
      })
  }

  private func upright(_ frame: UIImage) -> some View {
    VStack(spacing: 0) {
      topBar
      if viewer.capabilities.count > 1 { tabs }
      ZStack(alignment: .bottomTrailing) {
        Color.black
        canvas(frame, zoom: zoomTick)
        HStack(spacing: 10) {
          overlayButton("plus.magnifyingglass", "Zoom") { zoomTick += 1 }
          overlayButton("arrow.up.left.and.arrow.down.right", "Fullscreen") { fullscreen = true }
        }.padding(10)
      }
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .padding(.horizontal, 10).padding(.top, 8)
      controls
    }.background(Color(.systemBackground))
  }

  private var topBar: some View {
    HStack(spacing: 10) {
      Image(systemName: "laptopcomputer").font(.system(size: 18, weight: .semibold))
      Text("Connected").font(.system(size: 17, weight: .semibold))
        .lineLimit(1).minimumScaleFactor(0.75)
      Circle().fill(Color.green).frame(width: 9, height: 9).accessibilityHidden(true)
      Spacer()
      Button { sheet = .help } label: {
        Image(systemName: "questionmark.circle").font(.system(size: 22)).frame(width: 40, height: 40)
      }.accessibilityLabel("Help").foregroundStyle(.secondary)
      if viewer.canPause {
      Button { viewer.pause() } label: {
        Text("Pause").font(.system(size: 15, weight: .semibold))
          .padding(.horizontal, 14).frame(height: 36).background(Color(.secondarySystemFill), in: Capsule())
      }.accessibilityLabel("Pause").accessibilityHint("Turns off screen, mic and camera. Resume without scanning.")
      }
      Button(action: close) {
        Text("End").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
          .padding(.horizontal, 14).frame(height: 36).background(Color.red, in: Capsule())
      }.accessibilityLabel("End session")
    }.padding(.horizontal, 14).padding(.vertical, 6)
  }

  private var tabs: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(0..<viewer.capabilities.count, id: \.self) { index in
          let on = viewer.display == index
          Button { viewer.selectDisplay(index) } label: {
            Text("Screen \(index + 1)").font(.system(size: 15, weight: .semibold))
              .foregroundStyle(on ? Color.white : Color.primary)
              .padding(.horizontal, 16).frame(height: 34)
              .background(on ? Color.blue : Color(.secondarySystemFill), in: Capsule())
          }
          .accessibilityLabel("Screen \(index + 1)")
          .accessibilityAddTraits(on ? .isSelected : [])
        }
      }.padding(.horizontal, 14)
    }.padding(.top, 4)
  }

  private var controls: some View {
    VStack(spacing: 10) {
      if let text = statusText {
        Text(text).font(.footnote.weight(.semibold)).multilineTextAlignment(.center)
          .accessibilityAddTraits(.updatesFrequently)
      }
      if !viewer.capabilities.voice {
        Button { sheet = .voice } label: {
          Label("Set up voice on Mac", systemImage: "questionmark.circle")
            .font(.system(size: 15, weight: .medium))
        }
      }
      if viewer.touchControlAvailable {
        if viewer.touchControl == .requesting {
          Text(Self.approvePrompt).font(.footnote).foregroundStyle(.secondary)
        }
        TouchControlButton(mode: viewer.touchControl, toggle: viewer.toggleTouchControl)
      }
      HStack(spacing: 12) {
        micBar
        cameraBar
      }
    }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
  }

  private var micLabel: some View {
    MicLabel(on: viewer.talking, unavailable: viewer.capabilities.voice ? nil : "Voice isn’t set up on your Mac")
  }

  private var micBar: some View {
    let on = viewer.talking
    let enabled = viewer.capabilities.voice && !viewer.startingMic && viewer.talk != .stopping
    return Button {
      viewer.toggleTalk()
    } label: {
      micLabel
      .font(.system(size: 18, weight: .semibold))
      .foregroundStyle(on ? Color.black : Color.white)
      .frame(maxWidth: .infinity).frame(height: 56)
      .background(on ? Color.mint : Color.blue, in: Capsule())
      // The ring grows with the level the Mac reports for this turn.
      .overlay(Capsule().stroke(Color.mint.opacity(0.6), lineWidth: 2 + 6 * viewer.level)
        .opacity(on ? 1 : 0).animation(.easeOut(duration: 0.12), value: viewer.level))
    }
    .disabled(!enabled).opacity(enabled ? 1 : 0.4)
    .keyboardShortcut(.space, modifiers: [.control, .option])
  }

  private var cameraBar: some View {
    let on = viewer.cameraOn
    return Button {
      Task { await viewer.toggleCamera() }
    } label: {
      HStack(spacing: 8) {
        Image(systemName: on ? "camera.fill" : "camera")
        Text("Camera")
      }
      .font(.system(size: 18, weight: .semibold))
      .foregroundStyle(on ? Color.white : Color.primary)
      .frame(maxWidth: .infinity).frame(height: 56)
      .background(on ? Color.blue : Color(.secondarySystemFill), in: Capsule())
    }
    .disabled(viewer.cameraBusy)
    .accessibilityLabel("Camera")
    .accessibilityAddTraits(on ? .isSelected : [])
    .contextMenu {
      if on { Button("Flip camera", systemImage: "camera.rotate") { Task { await viewer.flipCamera() } } }
    }
    .overlay(alignment: .topTrailing) {
      if on {
        Button { Task { await viewer.flipCamera() } } label: {
          Image(systemName: "camera.rotate").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
            .frame(width: 30, height: 30).background(Color.black.opacity(0.6), in: Circle())
        }.offset(x: 4, y: -10).accessibilityLabel("Flip camera")
      }
    }
  }

  private func overlayButton(_ symbol: String, _ label: String, _ action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
        .frame(width: 40, height: 40).background(.black.opacity(0.62), in: Circle())
        .overlay(Circle().stroke(.white.opacity(0.28)))
    }.accessibilityLabel(label)
  }

  // MARK: Fullscreen, turned sideways

  // Same layout as the private-network session: a landscape Mac screen is
  // turned 90° to fill the portrait phone. Good for reading text.
  private func sideways(_ frame: UIImage) -> some View {
    GeometryReader { proxy in
      let vertical = proxy.size.height > proxy.size.width
      let w = max(proxy.size.width, proxy.size.height)
      let h = min(proxy.size.width, proxy.size.height)
      ZStack {
        Color.black
        canvas(frame)
        VStack(spacing: 10) {
          Spacer()
          if let text = statusText {
            Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.white)
              .padding(.horizontal, 14).padding(.vertical, 8)
              .background(.black.opacity(0.72), in: Capsule())
              .accessibilityAddTraits(.updatesFrequently)
          }
          if viewer.touchControl == .requesting {
            Text(Self.approvePrompt).font(.footnote.weight(.semibold)).foregroundStyle(.white)
              .padding(.horizontal, 14).padding(.vertical, 8)
              .background(.black.opacity(0.72), in: Capsule())
          }
          HStack(alignment: .center, spacing: 14) {
            round(46) {
              Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 18, weight: .semibold))
            } action: { fullscreen = false }
              .accessibilityLabel("Exit fullscreen")
            if viewer.capabilities.count > 1 { displayPicker }
            Spacer()
            if viewer.touchControlAvailable {
              TouchControlButton(mode: viewer.touchControl, toggle: viewer.toggleTouchControl)
            }
            round(46) {
              Image(systemName: viewer.cameraOn ? "camera.fill" : "camera")
                .font(.system(size: 18, weight: .semibold))
            } action: { Task { await viewer.toggleCamera() } }
              .accessibilityLabel("Camera")
            micButton
          }
        }.padding(.horizontal, 28).padding(.bottom, 32)
      }.frame(width: w, height: h).rotationEffect(.degrees(vertical ? 90 : 0))
        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
    }.ignoresSafeArea().statusBarHidden().persistentSystemOverlays(.hidden)
  }

  // A system menu would open upright while the screen is turned sideways,
  // so the picker cycles in place and stays readable in the rotated layout.
  private var displayPicker: some View {
    Button {
      viewer.selectDisplay((viewer.display + 1) % viewer.capabilities.count)
    } label: {
      Label("Screen \(viewer.display + 1) of \(viewer.capabilities.count)", systemImage: "display.2")
        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, 16).frame(height: 46)
        .background(.black.opacity(0.66), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.28)))
    }
    .accessibilityLabel("Screen \(viewer.display + 1) of \(viewer.capabilities.count)")
    .accessibilityHint("Shows the next Mac screen")
  }

  private var micButton: some View {
    let on = viewer.talking
    let enabled = viewer.capabilities.voice && !viewer.startingMic && viewer.talk != .stopping
    return Button {
      viewer.toggleTalk()
    } label: {
      micLabel
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(on ? Color.black : Color.white)
        .frame(width: 118, height: 56)
        .background(on ? Color.mint : Color.black.opacity(0.72), in: Capsule())
        .overlay(Capsule().stroke(on ? Color.mint : .white.opacity(0.42)))
        .overlay(Capsule().stroke(Color.mint.opacity(0.55), lineWidth: 2 + 6 * viewer.level)
          .opacity(on ? 1 : 0)
          .animation(.easeOut(duration: 0.12), value: viewer.level))
    }
    .disabled(!enabled).opacity(enabled ? 1 : 0.4)
    .keyboardShortcut(.space, modifiers: [.control, .option])
  }

  private var statusText: String? {
    if viewer.startingMic { return "Starting mic…" }
    switch viewer.talk {
    case .off:
      if viewer.talking { return "Mic on" }
      if let note = viewer.cameraNotice { return note }
      return viewer.cameraOn ? "Camera on. Skydive can see it on your Mac." : nil
    case .starting: return "Waiting for Skydive…"
    case .listening: return "Skydive is listening"
    case .stopping: return "Stopping…"
    case .notice(let text): return text
    }
  }

  private func round<Label: View>(
    _ size: CGFloat, @ViewBuilder label: () -> Label, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      label().frame(width: size, height: size).background(.black.opacity(0.66), in: Circle())
        .overlay(Circle().stroke(.white.opacity(0.28)))
    }.foregroundStyle(.white)
  }

  // MARK: Help

  private var helpText: some View {
    VStack(alignment: .leading, spacing: 14) {
      step("1", "Pick a screen.", "Pinch to zoom. With Control approved, slide to move the cursor, tap Click to select, and pan with two fingers.")
      step("2", "Check the mic.", "If the mic is off, tap it to talk. Wait for Skydive to say Listening. Turn it off when you’re done.")
      step("3", "Share your camera.", "A floating window appears on your Mac so Skydive can see what you see. Tap Camera again to close it.")
      step("4", "Fullscreen for reading.", "The expand button turns the screen sideways to fill your phone. Tap the shrink button to come back.")
      Text("Keep your Mac awake and unlocked. If you switch apps or lose service, come back here to reconnect. " + MenuTrust.helpEndNote(canReconnect: viewer.canReconnect))
        .font(.footnote).foregroundStyle(.secondary)
      Divider()
      Text("Pairhop by Hershey G").font(.footnote.weight(.semibold))
      Text("Pairhop lets you see your Mac’s screens, show your phone camera and talk to Skydive from your phone. Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.")
        .font(.footnote).foregroundStyle(.secondary)
    }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
  }

  private var voiceText: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text("This session is view only. Your Mac didn’t turn voice on.").font(.headline)
      step("1", "Open Pairhop on your Mac.", "Click the parachute in the menu bar.")
      step("2", "Finish voice setup.", "Follow the steps in the menu until it says voice is ready.")
      step("3", "Make sure Skydive is running.", "Open Skydive in the ChatGPT sidebar.")
      let restart = MenuTrust.voiceRestartStep(canReconnect: viewer.canReconnect)
      step("4", restart.title, restart.body)
    }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
  }

  private func step(_ number: String, _ title: String, _ body: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Text(number).font(.subheadline.weight(.bold)).foregroundStyle(.white)
        .frame(width: 26, height: 26).background(Color.blue, in: Circle())
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.body.weight(.semibold))
        Text(body).foregroundStyle(.secondary)
      }
    }
  }

  private var status: some View {
    VStack(spacing: 18) {
      HStack {
        Text("Mac screen").font(.headline)
        Spacer()
        if case .failed = viewer.phase {
          Button("Close", action: close).padding(8)
        } else {
          Button("End session", action: close).padding(8).foregroundStyle(.red)
        }
      }.padding(.horizontal, 16)
      Spacer(minLength: 0)
      if viewer.paused {
        Image(systemName: "pause.circle").font(.system(size: 44)).foregroundStyle(.secondary)
        Text("Paused").font(.title2.bold())
        Text("Screen, mic and camera are off. Your Mac keeps the session, so you can come back without scanning.")
          .foregroundStyle(.secondary)
        Button { viewer.unpause() } label: {
          Text("Resume").font(.headline).foregroundStyle(.white)
            .padding(.horizontal, 28).frame(height: 44).background(Color.blue, in: Capsule())
        }.padding(.top, 4)
      } else {
      switch viewer.phase {
      case .connecting:
        if viewer.showsCodeEntry {
          MenuCodeField(viewer: viewer)
        } else {
          Text("Connecting to your Mac…")
          LoadingBar()
          Text("Keep the Pairhop menu open on your Mac until six digits appear here.")
            .font(.footnote).foregroundStyle(.secondary)
        }
      case .verify(let code):
        Text("Approve on your Mac").font(.title2.bold())
        Text("Enter these six digits in the Pairhop menu, then select Connect my phone.")
          .foregroundStyle(.secondary)
        Text(code).font(.system(.largeTitle, design: .monospaced, weight: .bold))
          .accessibilityLabel(code.map(String.init).joined(separator: " "))
          .privacySensitive()
        Text(MenuPairingLifecycle.verifyHint).font(.footnote).foregroundStyle(.secondary)
      case .approved:
        Text("Waiting for the first screen…")
        LoadingBar()
      case .reconnecting:
        Text("Reconnecting to your Mac…")
        LoadingBar()
        if viewer.awaitingSavedMac {
          Text("Waiting for your Mac to respond. Make sure it’s awake and unlocked.")
            .font(.subheadline).foregroundStyle(.secondary).padding(.horizontal)
        }
      case .waiting:
        Text(MenuTrust.waitingMessage(canReconnect: viewer.canReconnect))
          .foregroundStyle(.secondary)
        Button("Retry connection", action: viewer.retryNow).padding(8)
      case .failed(let message):
        Text(message).foregroundStyle(.secondary)
        if viewer.awaitingSavedMac {
          Button("Pair again", action: pairAgain).foregroundStyle(ocean).frame(minHeight: 44)
        }
      }
      }
      Spacer(minLength: 0)
    }
    .multilineTextAlignment(.center)
    .padding(.vertical, 12)
  }
}

/// The code from the Mac menu, typed here while the connection is made in parallel. Shows 123-456, accepts a paste
/// with or without the hyphen or spaces, and submits with Connect or Return/Go once six digits are in.
struct MenuCodeField: View {
  @ObservedObject var viewer: MenuViewer
  @State private var text = ""
  @FocusState private var focused: Bool

  var body: some View {
    VStack(spacing: 14) {
      Text("Enter the code").font(.title2.bold())
      Text(MenuCodeEntry.prompt).foregroundStyle(.secondary)
      if viewer.codeSubmitted {
        Text(MenuCodeEntry.checking)
        LoadingBar()
      } else {
        TextField("123-456", text: $text)
          .font(.system(.largeTitle, design: .monospaced, weight: .bold))
          .multilineTextAlignment(.center)
          .keyboardType(.numberPad)
          .autocorrectionDisabled()
          .textInputAutocapitalization(.never)
          .submitLabel(.go)
          .focused($focused)
          .privacySensitive()
          .onChange(of: text) { old, new in
            let shown = MenuCodeEntry.field(new)
            if shown != new { text = shown }
            // The number pad has no Return: the sixth digit (typed or pasted) connects, once.
            if MenuCodeEntry.shouldAutoSubmit(old: old, new: new, alreadySent: viewer.codeSubmitted) { submit(new) }
          }
          .onSubmit { submit(text) }
          .padding(.horizontal, 24)
        Button { submit(text) } label: {
          Text("Connect").font(.headline).foregroundStyle(.white)
            .padding(.horizontal, 28).frame(height: 44)
            .background(MenuCodeEntry.canSubmit(text, alreadySent: viewer.codeSubmitted) ? Color.blue : Color.gray,
              in: Capsule())
        }
        .disabled(!MenuCodeEntry.canSubmit(text, alreadySent: viewer.codeSubmitted))
        Text("Connecting to your Mac…").font(.footnote).foregroundStyle(.secondary)
      }
    }
    .onAppear { focused = true }
  }

  private func submit(_ typed: String) {
    guard let code = MenuCodeEntry.submission(typed) else { return }
    viewer.submitCode(code)
    // The field is gone once submitted; do not keep the digits on screen or in state.
    text = ""
  }
}
