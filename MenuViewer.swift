// SPDX-License-Identifier: GPL-3.0-only
import AVFAudio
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

@MainActor
final class MenuViewer: NSObject, ObservableObject, WKNavigationDelegate {
  enum Phase {
    case connecting, verify(String), approved, reconnecting, waiting, failed(String)
  }

  @Published private(set) var phase = Phase.connecting
  @Published private(set) var image: UIImage?
  @Published private(set) var webView: WKWebView?
  @Published private(set) var capabilities = MenuCapabilities()
  @Published private(set) var display = 0
  @Published private(set) var talking = false
  @Published private(set) var talk = TalkState.off {
    didSet {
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
  private var active = false
  private var closed = false

  private final class Messages: NSObject, WKScriptMessageHandler {
    weak var viewer: MenuViewer?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      guard let viewer, message.webView === viewer.webView, message.frameInfo.isMainFrame,
        let body = message.body as? [String: Any], let kind = body["kind"] as? String
      else { return }
      viewer.receive(kind, body["value"] as? String)
    }
  }

  init(_ invite: MenuInvite, restoring: Bool = false) {
    self.invite = restoring ? nil : invite
    recovery = restoring ? invite : nil
  }

  func resume() {
    #if DEBUG
      menuTrace("resume closed=\(closed) active=\(active)")
    #endif
    guard !closed, !active else { return }
    active = true
    if recovery != nil {
      reconnectUntil = .now + .seconds(120)
      failures = 0
      reconnect()
    } else if let invite {
      begin(invite, resuming: false)
    }
  }

  func retryNow() {
    guard active, !closed, recovery != nil else { return }
    reconnectUntil = .now + .seconds(120)
    failures = 0
    reconnect()
  }

  func suspend() {
    #if DEBUG
      menuTrace("suspend")
    #endif
    active = false
    stopAttempt()
    if recovery != nil { phase = .reconnecting }
  }

  private func begin(_ invite: MenuInvite, resuming: Bool) {
    guard active, !closed else { return }
    guard let document else { return fail("The viewer is missing from this build.") }
    self.invite = invite
    phase = resuming ? .reconnecting : .connecting
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let messages = Messages()
    messages.viewer = self
    config.userContentController.add(messages, name: "menuViewer")
    let view = WKWebView(frame: .zero, configuration: config)
    view.navigationDelegate = self
    view.isUserInteractionEnabled = false
    webView = view
    arm(resuming ? 35 : 45, "Your Mac didn’t answer. Open the Pocketdive menu, keep it open and scan the new QR.")
    view.loadFileURL(document, allowingReadAccessTo: document)
  }

  private func arm(_ seconds: Int, _ message: String) {
    deadline?.cancel()
    deadline = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled, let self else { return }
      self.interrupted(message)
    }
  }

  private func reconnect() {
    guard active, !closed, let recovery else { return }
    stopAttempt()
    guard let until = reconnectUntil, .now < until else {
      phase = .waiting
      return
    }
    phase = .reconnecting
    let delay = failures == 0 ? 0 : min(12, 1 << min(failures - 1, 4))
    #if DEBUG
      menuTrace("reconnect in \(delay)s")
    #endif
    retry = Task { [weak self] in
      do {
        try await Task.sleep(for: .seconds(delay))
        let invite = try await MenuSignaling(invite: recovery).wake()
        try Task.checkCancellation()
        self?.begin(invite, resuming: true)
      } catch MenuPairError.ended {
        if !Task.isCancelled { self?.fail("The Mac ended this session. Scan a fresh QR to reconnect.") }
      } catch {
        if !Task.isCancelled { self?.interrupted("Could not reconnect.") }
      }
    }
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
    guard active, !closed, webView === self.webView, let invite, attempt == nil else { return }
    let resuming = recovery != nil
    attempt = Task { [weak self, weak webView] in
      do {
        try await MenuSignaling(invite: invite).join(resuming: resuming) { offer in
          guard let self, let webView else { throw CancellationError() }
          return try await self.answer(offer, view: webView, resuming: resuming)
        }
        try Task.checkCancellation()
        _ = try await webView?.callAsyncJavaScript(
          "answerSent()", arguments: [:], in: nil, contentWorld: .page)
      } catch {
        #if DEBUG
          menuTrace("join failed: \(String(describing: error))")
        #endif
        guard !Task.isCancelled else { return }
        self?.interrupted((error as? MenuPairError)?.errorDescription ??
          "Could not connect to the Mac. Scan a fresh QR.")
      }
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
    if webView === self.webView { interrupted("The screen viewer closed. Scan a fresh QR.") }
  }

  private func receive(_ kind: String, _ value: String?) {
    #if DEBUG
      menuTrace("js \(kind) \(kind == "ended" ? value ?? "" : "")")
    #endif
    guard active, !closed else { return }
    switch (kind, phase) {
    case ("verify", .connecting):
      guard let value, value.range(of: "^[0-9]{6}$", options: .regularExpression) != nil else { return }
      phase = .verify(value)
      // The Mac waits one minute for the digits.
      arm(70, "The code wasn’t entered on your Mac in time. Scan the new QR.")
    case ("approved", .verify), ("approved", .reconnecting):
      let updated = value.flatMap { invite?.rekey($0) }
      if recovery != nil && updated == nil {
        return interrupted("The Mac could not renew the session.")
      }
      if let updated {
        // Save before the first ping acknowledges the Mac's key rotation.
        do { try Vault.saveRecovery(updated) } catch { Vault.clearRecovery() }
        recovery = updated
      }
      invite = nil
      deadline?.cancel()
      deadline = nil
      failures = 0
      reconnectUntil = nil
      phase = .approved
      if display > 0 {
        webView?.evaluateJavaScript("selected = \(display)", completionHandler: nil)
      }
      webView?.evaluateJavaScript("beginViewing()", completionHandler: nil)
    case ("capabilities", .verify), ("capabilities", .reconnecting):
      guard let data = value?.data(using: .utf8),
        let offered = try? JSONDecoder().decode(MenuCapabilities.self, from: data),
        (1...16).contains(offered.count)
      else { return fail("The screen session could not be verified. Scan a fresh QR.") }
      capabilities = offered
      if display >= offered.count { display = 0 }
    case ("muted", .approved):
      if talking { stopTalking(verify: false, notice: nil) }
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
      image = frame
      webView?.evaluateJavaScript("frameDisplayed()", completionHandler: nil)
    case ("ended", _):
      switch value {
      case "screen":
        fail("Allow Pocketdive to record the screen in Mac System Settings, then scan again.")
      case "audio":
        fail("Your Mac couldn’t play the phone’s audio. Check the microphone setup in Pocketdive.")
      case "host":
        if recovery != nil {
          fail("The Mac ended this session. Scan a fresh QR to reconnect.")
        } else {
          fail("The Mac didn’t approve this session. Scan a fresh QR and check the six digits.")
        }
      case "protocol":
        fail("The screen session could not be verified. Scan a fresh QR.")
      default:
        // The Mac closes right after a rejected code, so "host" can be lost.
        if case .verify = phase {
          fail("The Mac didn’t approve this session. Scan a fresh QR and check the six digits.")
        } else {
          interrupted("The connection ended before approval. Scan a fresh QR.")
        }
      }
    default: break
    }
  }

  private func interrupted(_ message: String) {
    #if DEBUG
      menuTrace("interrupted: \(message) failures=\(self.failures)")
    #endif
    guard active, !closed else { return }
    guard recovery != nil else { return fail(message) }
    if reconnectUntil == nil { reconnectUntil = .now + .seconds(120) }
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
    endVoice()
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

  // MARK: Display picker

  func selectDisplay(_ index: Int) {
    guard case .approved = phase, index != display, (0..<capabilities.count).contains(index) else { return }
    display = index
    webView?.callAsyncJavaScript(
      "selectDisplay(index)", arguments: ["index": index], in: nil, in: .page, completionHandler: nil)
  }

  // MARK: Talk to Skydive

  func toggleTalk() async {
    if talking { return stopTalking(verify: true, notice: nil) }
    guard case .approved = phase, image != nil, capabilities.voice, voice == nil else { return }
    let allowed = await AVAudioApplication.requestRecordPermission()
    guard case .approved = phase, active, !talking, voice == nil, let view = webView else { return }
    guard allowed else {
      talk = .notice("Allow microphone access for Pocketdive in iPhone Settings.")
      return
    }
    turn = capabilities.meter ? String(UInt32.random(in: 1...UInt32.max)) : ""
    pendingStop = ""
    let started = try? await view.callAsyncJavaScript(
      "return startMic(id)", arguments: ["id": turn], in: nil, contentWorld: .page)
    guard (started as? Bool) == true, view === webView, case .approved = phase else { return }
    let v = Voice()
    voice = v
    do {
      try v.start(frameBytes: 960) { [weak self] data, done in
        let packet = data.base64EncodedString()
        Task { @MainActor in
          guard let self, self.voice === v, let view = self.webView else { return done() }
          view.callAsyncJavaScript(
            "return sendAudio(packet)", arguments: ["packet": packet], in: nil, in: .page
          ) { result in
            done()
            if case .success(let sent) = result, (sent as? Bool) == true {
              self.lastAudio = .now
            }
          }
        }
      }
    } catch {
      voice = nil
      webView?.evaluateJavaScript("stopMic(null)", completionHandler: nil)
      talk = .notice("Microphone unavailable.")
      return
    }
    talking = true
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
    let wasTalking = talking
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
    watchdog?.cancel()
    watchdog = nil
    voice?.stop()
    voice = nil
    talking = false
    turn = ""
    level = 0
  }

  private func awaitStatus(_ state: TalkState) {
    talk = state
    statusTimer?.cancel()
    statusTimer = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(6500))
      guard !Task.isCancelled, let self, self.talk == state else { return }
      self.pendingStop = ""
      self.talk = .notice("Check Skydive on your Mac. It may not have heard the change.")
    }
  }

  func close() {
    #if DEBUG
      menuTrace("close")
    #endif
    guard !closed else { return }
    closed = true
    invite = nil
    if let recovery {
      Vault.clearRecovery()
      Task { await MenuSignaling(invite: recovery).revoke() }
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

  var body: some View {
    Group {
      if let frame = viewer.image { screen(frame) } else { status }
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
    // Auto-lock would background the app, dropping the session or, before
    // approval, using up the QR.
    .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
  }

  // Same layout as the private-network session: a landscape Mac screen is
  // turned 90° to fill the portrait phone.
  private func screen(_ frame: UIImage) -> some View {
    GeometryReader { proxy in
      let vertical = proxy.size.height > proxy.size.width
      let w = max(proxy.size.width, proxy.size.height)
      let h = min(proxy.size.width, proxy.size.height)
      ZStack {
        Color.black
        RemoteCanvas(frame: frame)
          .accessibilityLabel("Shared Mac screen")
        VStack(spacing: 10) {
          Spacer()
          if let text = statusText {
            Text(text).font(.footnote.weight(.semibold)).foregroundStyle(.white)
              .padding(.horizontal, 14).padding(.vertical, 8)
              .background(.black.opacity(0.72), in: Capsule())
              .accessibilityAddTraits(.updatesFrequently)
          }
          HStack(alignment: .center, spacing: 14) {
            round(46) {
              Image(systemName: "xmark").font(.system(size: 18, weight: .semibold))
            } action: { close() }
              .accessibilityLabel("Close")
            if viewer.capabilities.count > 1 { displayPicker }
            Spacer()
            if viewer.capabilities.voice { micButton }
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
      Label("Display \(viewer.display + 1) of \(viewer.capabilities.count)", systemImage: "display.2")
        .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, 16).frame(height: 46)
        .background(.black.opacity(0.66), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.28)))
    }
    .accessibilityLabel("Display \(viewer.display + 1) of \(viewer.capabilities.count)")
    .accessibilityHint("Shows the next Mac display")
  }

  private var micButton: some View {
    let on = viewer.talking
    return Button {
      Task { await viewer.toggleTalk() }
    } label: {
      Image(systemName: on ? "mic.fill" : "mic.slash.fill")
        .font(.system(size: 22, weight: .semibold))
        .foregroundStyle(on ? Color.black : Color.white)
        .frame(width: 56, height: 56)
        .background(on ? Color.mint : Color.black.opacity(0.72), in: Circle())
        .overlay(Circle().stroke(on ? Color.mint : .white.opacity(0.42)))
        // The ring grows with the level the Mac reports for this turn.
        .overlay(Circle().stroke(Color.mint.opacity(0.55), lineWidth: 3)
          .scaleEffect(1 + 0.35 * viewer.level).opacity(on ? 1 : 0)
          .animation(.easeOut(duration: 0.12), value: viewer.level))
    }
    .accessibilityLabel(on ? "Mute" : "Talk to Skydive")
    .keyboardShortcut(.space, modifiers: [.control, .option])
    .disabled(viewer.talk == .stopping)
  }

  private var statusText: String? {
    switch viewer.talk {
    case .off: viewer.talking ? "Mic on" : nil
    case .starting: "Waiting for Skydive…"
    case .listening: "Skydive is listening"
    case .stopping: "Stopping…"
    case .notice(let text): text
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

  private var status: some View {
    VStack(spacing: 18) {
      HStack {
        Text("Mac screen").font(.headline)
        Spacer()
        Button("Close", action: close).padding(8)
      }.padding(.horizontal, 16)
      Spacer(minLength: 0)
      switch viewer.phase {
      case .connecting:
        ProgressView("Connecting to your Mac…")
        Text("Keep the Pocketdive menu open on your Mac until six digits appear here.")
          .font(.footnote).foregroundStyle(.secondary)
      case .verify(let code):
        Text("Approve on your Mac").font(.title2.bold())
        Text("Enter these six digits in the Pocketdive menu, then select Connect my phone.")
          .foregroundStyle(.secondary)
        Text(code).font(.system(.largeTitle, design: .monospaced, weight: .bold))
          .accessibilityLabel(code.map(String.init).joined(separator: " "))
          .privacySensitive()
      case .approved:
        ProgressView("Waiting for the first screen…")
      case .reconnecting:
        ProgressView("Reconnecting to your Mac…")
      case .waiting:
        Text("The Mac is still unreachable. Retry when it is online or close to pair again.")
          .foregroundStyle(.secondary)
        Button("Retry connection", action: viewer.retryNow).padding(8)
      case .failed(let message):
        Text(message).foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
    }
    .multilineTextAlignment(.center)
    .padding(.vertical, 12)
  }
}
