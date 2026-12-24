// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

private let blue = Color(red: 0.30, green: 0.66, blue: 1)
private let ink = Color(red: 0.05, green: 0.098, blue: 0.17)
private let sky = Bundle.main.url(forResource: "sky", withExtension: "webp").flatMap { NSImage(contentsOf: $0) }

struct Panel: View {
  @ObservedObject var m: Model
  private let onSizeChange: ((CGSize) -> Void)?
  @State private var settings = false
  @State private var advanced = false
  @State private var trustedDevices = false
  @State private var privatePairingBlocked = false
  @State private var terms = false
  @State private var accessHelp = false
  @State private var confirmForget = false
  @FocusState private var codeFocused: Bool

  init(m: Model, confirmingForget: Bool = false, onSizeChange: ((CGSize) -> Void)? = nil) {
    _m = ObservedObject(wrappedValue: m)
    self.onSizeChange = onSizeChange
    _confirmForget = State(initialValue: confirmingForget)
  }

  var body: some View {
    ViewThatFits(in: .vertical) {
      menu.fixedSize(horizontal: false, vertical: true)
      ScrollView { menu }.frame(height: m.menuHeight)
    }.frame(width: 358).frame(maxHeight: m.menuHeight)
      .fixedSize(horizontal: false, vertical: true).background(ink)
      .onGeometryChange(for: CGSize.self) { $0.size } action: { onSizeChange?($0) }
      .onDisappear {
        settings = false; advanced = false; trustedDevices = false; terms = false; accessHelp = false; confirmForget = false
        privatePairingBlocked = false
      }
      .task {
        while !Task.isCancelled && !m.testMode {
          do { try await Task.sleep(for: .seconds(1)) } catch { return }
          if !settings && (!m.ended || m.paired) && !m.readyForQR { m.checkSetup() }
          if !settings && m.voiceSetup { m.voiceSetupProgress() }
        }
      }
  }

  private var menu: some View {
    VStack(alignment: .leading, spacing: 0) {
      ZStack(alignment: .leading) {
        Color.blue
        if let sky { Image(nsImage: sky).resizable().scaledToFill() }
        LinearGradient(colors: [ink.opacity(0.54), .clear], startPoint: .leading, endPoint: .trailing)
        VStack(alignment: .leading, spacing: 4) {
          Text("Pairhop").font(.system(size: 25, weight: .bold, design: .rounded))
          Text("Pair once. Hop anywhere.").font(.callout.weight(.medium))
        }.padding(19)
      }.frame(width: 358, height: 150).clipped()

      VStack(alignment: .leading, spacing: 14) {
        if advanced {
          advancedSettings
        } else if trustedDevices {
          trustedControlDevices
        } else if settings {
          preferences
        } else if m.handoffInProgress {
          heading("Switching devices", "arrow.left.arrow.right")
          detail("Closing the previous session and releasing its microphone.")
          if m.handoffDestination != nil {
            Button("Cancel switch") { m.cancelDeviceHandoff() }
          }
        } else if let request = m.handoffRequest {
          heading(request.destination.title, "arrow.left.arrow.right")
          detail(request.destination.detail)
          action(request.destination.button, "arrow.right.circle") { m.decideDeviceHandoff(request.id, allow: true) }
          Button("Cancel") { m.decideDeviceHandoff(request.id, allow: false) }
        } else {
          if m.showsPairXRShortcut && !confirmForget {
            Button(action: openPairXR) {
              HStack {
                Label("Pairhop XR", systemImage: "vision.pro")
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
              }
              .font(.system(size: 14, weight: .semibold))
              .padding(.horizontal, 12).padding(.vertical, 10)
              .background(.white.opacity(0.08), in: .rect(cornerRadius: 10))
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open sharing for your glasses")
            if privatePairingBlocked { detail(pairXRBlockedMessage) }
          }
          switch m.mainScreen {
          case .privateViewer: privateViewer
          case .live: live
          case .pairedNeedsScreen:
            // Missing Screen Recording is never "Ready", paired or not.
            screenStep
          case .pairedCard: pairedCard
          case .sessionClosed:
            Text("Session closed").font(.title3.bold())
            if !m.notice.isEmpty && m.notice != m.micRecoveryNotice { detail(m.notice) }
            action("New pairing code", "arrow.clockwise") { m.opened() }
          case .verification: verification
          case .pairing: pairing
          case .setup: setup
          }
        }
        if let consent = m.pairhopConsent, m.handoffRequest == nil {
          Divider()
          VStack(alignment: .leading, spacing: 8) {
            heading(consent.title, "lock.shield")
            detail(consent.detail)
            if m.canRememberPairhopDevice {
              Toggle("Remember this device", isOn: Binding(get: { m.rememberPairhopDevice },
                set: { m.setRememberPairhopDevice($0) })).toggleStyle(.checkbox)
              detail("Allow control when this device asks in a future private session.")
            }
            HStack(spacing: 14) {
              Button("Deny") { m.decidePairhop(false) }
              Button("Allow") { m.decidePairhop(true) }
            }
          }
        }
        if m.pairhopControlActive {
          Divider()
          Label("Remote pointer active", systemImage: "cursorarrow").foregroundStyle(.orange)
          action("Stop remote control", "stop.circle") { m.revokePairhopControl() }
        }
        if let recovery = m.micRecoveryNotice {
          detail(recovery)
          if !m.voice {
            Button("Check microphone again") { m.retryMicrophoneRelease() }
            detail("If the Mac mic stays off, mute Skydive before choosing your mic in Sound settings.")
          }
        }
        if !settings && !m.ended && !m.notice.isEmpty && m.notice != m.micRecoveryNotice && (m.connected || m.running) {
          Text(m.notice).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
        Divider()
        HStack {
          Button {
            if advanced { advanced = false; return }
            if trustedDevices { trustedDevices = false; return }
            m.cancelPermissionWait()
            if !settings && m.pocket && !m.connected { m.stop() }
            settings.toggle()
            if !settings { m.opened() }
          } label: {
            Label(settings ? "Back" : "Settings", systemImage: settings ? "chevron.left" : "gearshape")
          }.buttonStyle(.plain).foregroundStyle(blue)
            .disabled(m.installingMic || m.handoffInProgress || m.handoffRequest != nil)
          Spacer()
          Button("Quit Pairhop") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
      }.padding(19)
    }.frame(width: 358).background(ink).foregroundStyle(.white).preferredColorScheme(.dark)
      .toggleStyle(.switch).controlSize(.small).tint(blue)
  }

  /// A trusted iPhone is saved: the Mac waits for Start session on the phone. No code, no QR.
  private var pairedCard: some View {
    VStack(alignment: .leading, spacing: 12) {
      heading(Model.pairedHeading, "iphone.gen3")
      Text(m.pairedName).font(.system(size: 15, weight: .medium)).lineLimit(1).truncationMode(.tail)
        .accessibilityLabel("Paired iPhone " + m.pairedName)
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Circle().fill(m.listenerReady ? Color.mint : Color.orange).frame(width: 8, height: 8)
        Text(m.pairedStatusLine)
          .font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.86))
          .fixedSize(horizontal: false, vertical: true)
      }
      if !m.pairedNotice.isEmpty && m.pairedNotice != m.micRecoveryNotice { Text(m.pairedNotice).font(.system(size: 13)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
      if !m.voiceReady {
        HStack(spacing: 6) {
          Text("Voice isn’t set up.").font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.6))
          Button("Set up voice") { m.beginVoiceSetup() }.buttonStyle(.plain).foregroundStyle(blue)
            .font(.system(size: 12, weight: .medium))
        }
      }
      if confirmForget {
        VStack(alignment: .leading, spacing: 8) {
          detail("Forget this iPhone? It will need a new code to pair again.")
          HStack(spacing: 18) {
            Button("Forget") { confirmForget = false; m.forgetFromMenu() }
              .buttonStyle(.plain).foregroundStyle(Color(red: 1, green: 0.5, blue: 0.45))
            Button("Cancel") { confirmForget = false }.buttonStyle(.plain).foregroundStyle(blue)
          }.font(.system(size: 13, weight: .medium))
        }.padding(12).background(.white.opacity(0.07), in: .rect(cornerRadius: 12))
      } else {
        Button("Forget this iPhone") { confirmForget = true }
          .buttonStyle(.plain).foregroundStyle(Color.white.opacity(0.72)).font(.system(size: 12))
      }
    }
  }

  @ViewBuilder private var screenStep: some View {
    heading("Show your Mac on your phone", "display")
    detail("Allow Screen Recording to see all your displays.")
    action("Allow screen access", "display") { m.permissions(false, fromSetup: true) }
  }

  @ViewBuilder private var setup: some View {
    if m.installingMic {
      HStack(spacing: 10) {
        ProgressView().controlSize(.small)
        Text("Setting up your microphone…").font(.headline)
      }
    } else if !m.skydiveOK && !m.viewOnly {
      heading("Open Skydive", "waveform")
      detail("Select Skydive in the ChatGPT sidebar on this Mac.")
      action("Open ChatGPT", "arrow.up.right") { m.openSkydiveSetup() }
    } else if !m.screenOK {
      screenStep
    } else if m.needsRestart {
      heading("Restart to enable voice", "arrow.clockwise")
      detail("Your microphone is installed. Restart your Mac when you’re ready.")
    } else if !m.driver {
      microphoneConsent
    } else if !m.accessOK && m.autoListen {
      heading("Talk to Skydive", "waveform")
      detail("Accessibility lets Pairhop control Skydive’s mic. It grants broad access to your Mac.")
      action("Allow Accessibility", "accessibility") { m.permissions(true, fromSetup: true) }
      Button(accessHelp ? "Hide help" : "Already allowed?") { accessHelp.toggle() }
        .buttonStyle(.plain).foregroundStyle(blue)
      if accessHelp {
        detail("In Accessibility, remove Pairhop with −. Then drag this copy in from the card next to Settings and turn it on.")
        Button("Show this copy in Finder") {
          NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        }
      }
    } else if m.paired {
      action("Done", "checkmark") { m.opened() }
    } else {
      action("Show pairing code", "qrcode") { m.opened() }
    }
    if (m.screenOK || !m.skydiveOK) && !m.viewOnly && !m.readyForQR && !m.installingMic {
      Button("Continue without voice") { m.continueWithoutVoice() }
        .buttonStyle(.plain).foregroundStyle(blue).frame(maxWidth: .infinity)
    }
  }

  @ViewBuilder private var microphoneConsent: some View {
    heading("Use your iPhone mic", "mic")
    if let text = MicrophoneSetup.license, MicrophoneSetup.validBundle {
      detail("Pairhop downloads BlackHole 2ch from Existential Audio. Setup needs admin approval and a Mac restart.")
      Button { terms.toggle() } label: {
        Label(terms ? "Hide license" : "View license", systemImage: terms ? "chevron.up" : "chevron.down")
          .font(.system(size: 13, weight: .medium))
      }.buttonStyle(.plain).foregroundStyle(blue)
      if terms {
        ScrollView {
          Text(text).textSelection(.enabled).font(.system(size: 12))
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }.frame(height: 150).background(.white.opacity(0.07), in: .rect(cornerRadius: 10))
      }
      if m.installFailed { detail("Couldn’t install the microphone. Try again or continue without voice.") }
      action("Agree & Install", "mic") { m.installDriver() }
    } else {
      detail("The microphone component couldn’t be verified. Get a fresh copy of Pairhop.")
    }
  }

  private var verification: some View {
    VStack(alignment: .leading, spacing: 12) {
      heading("Check your phone", "lock.iphone")
      detail("Enter the six digits on your own phone. Never use a code someone sent you.")
      Text(PairCode.legacyWarning).font(.footnote.weight(.semibold)).foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
      TextField("123-456", text: $m.phoneField)
        .font(.system(size: 24, weight: .medium, design: .monospaced))
        .multilineTextAlignment(.center).textFieldStyle(.roundedBorder)
        .focused($codeFocused)
        // The digits go straight into the field, also from a remote-desktop keyboard.
        .onAppear { codeFocused = true }
        .onChange(of: m.codeFocus) { _, _ in codeFocused = true }
        .onSubmit { m.submitPhoneField() }
      detail(m.viewOnly ? "This phone can see all displays and show its camera on your Mac." :
        "This phone can see all displays, show its camera and give Skydive voice commands.")
      action("Connect my phone", "checkmark.shield") { m.approvePhone() }
        .disabled(!m.canApprove).opacity(m.canApprove ? 1 : 0.5)
      Button("Decline") { m.declinePhone() }
        .buttonStyle(.plain).foregroundStyle(blue).frame(maxWidth: .infinity)
    }
  }

  private var pairing: some View {
    VStack(spacing: 11) {
      Text(m.pairing ? "Connecting…" : "Scan with your iPhone camera").font(.system(size: 18, weight: .semibold))
      if let qr = m.qr {
        code(qr)
        if m.showsPairCode { pairCodeView }
        detail(m.showsPairCode
          ? "Tap the link in Camera. Keep this code private."
          : "Tap the link in Camera. You’ll enter the six digits from your phone here. Keep this code private.")
        HStack(spacing: 18) {
          Button { m.copyLink() } label: {
            Label(m.linkCopied ? "Copied" : "Copy link", systemImage: m.linkCopied ? "checkmark" : "doc.on.doc")
          }.buttonStyle(.plain).foregroundStyle(blue)
          Button { m.newCode() } label: {
            Label("New code", systemImage: "arrow.clockwise")
          }.buttonStyle(.plain).foregroundStyle(blue)
        }
        if m.linkCopied {
          detail("Away from your Mac? Paste it in the Pairhop iPhone app. It works for a couple of minutes.")
        }
      } else if m.showsPairCode {
        pairCodeView
        detail("Almost there. Your screen will show up on your iPhone.")
      } else {
        ProgressView().frame(height: 74)
        detail(m.pairing ? "Almost there. Your screen will show up on your iPhone." : "Creating a private connection…")
      }
    }.multilineTextAlignment(.center).frame(maxWidth: .infinity)
  }

  /// The six digits for the iPhone. Large, selectable text is off on purpose
  /// and there is no copy button: the person reads it and types it on the phone.
  private var pairCodeView: some View {
    VStack(spacing: 2) {
      Text(m.pairCodeText)
        .font(.system(size: 34, weight: .semibold, design: .monospaced))
        .accessibilityLabel("Pairing code " + m.pairCodeText.map(String.init).joined(separator: " "))
      // Until the phone says which check it does, the label stays neutral.
      Text(PairCode.label(entry: m.codeEntry))
        .font(.footnote).foregroundStyle(.secondary)
    }
  }

  private var live: some View {
    VStack(alignment: .leading, spacing: 14) {
      heading(m.recovering ? "Reconnecting…" : m.connected ? "iPhone connected" : "Connecting…", "iphone.gen3")
      if m.recovering {
        detail(m.trustedListening ? "Sharing is paused. Open Pairhop on your iPhone and tap Start session." :
          "Sharing is paused. Return to the same tab on your iPhone to reconnect.")
      } else if m.pocket || m.trustedListening {
        detail(m.offeredDisplays == 1 ? "Your Mac display is visible on your phone." :
          m.offeredDisplays == 2 ? "Both displays are available on your phone." :
          "All \(m.offeredDisplays) displays are available on your phone.")
        Label(m.cameraOn ? "Phone camera on" : "Phone camera off", systemImage: m.cameraOn ? "video.fill" : "video.slash")
      } else {
        detail("End the session in the Mac tab to stop sharing your screen.")
      }
      meter
      handoffButton
      action(m.pocket || m.trustedListening ? "End session" : "Disconnect voice", "power") {
        if m.pocket || m.trustedListening {
          m.endSession()
        } else {
          m.disconnectBrowser()
        }
      }
    }
  }

  private var meter: some View {
    HStack {
      Image(systemName: m.voice ? "mic.fill" : "mic.slash").foregroundStyle(m.voice ? blue : Color.gray)
      Text(m.microphoneStatusLabel)
      Spacer()
      HStack(spacing: 3) {
        ForEach(0..<18) { i in
          Capsule().fill(i < m.level ? blue : Color.white.opacity(0.18)).frame(
            width: 4, height: CGFloat([6, 10, 15, 12, 18, 9][i % 6]))
        }
      }
    }.padding(12).background(.white.opacity(0.07), in: .rect(cornerRadius: 12))
  }

  @ViewBuilder private var preferences: some View {
    heading("Settings", "gearshape")
    setting("Open at login", "Start Pairhop when you sign in to this Mac.",
      Binding(get: { m.login }, set: { m.setLogin($0) }))
    if m.paired && !m.remote ? (!m.voiceReady && m.canBeginVoiceSetup) : (m.viewOnly && m.child == nil) {
      action("Set up voice", "mic") { settings = false; m.beginVoiceSetup() }
    }
    if !m.notice.isEmpty && m.notice != m.micRecoveryNotice { detail(m.notice) }
    if m.hasTrustedIPhone {
      Divider()
      HStack {
        Label("Paired iPhone", systemImage: "iphone.gen3")
        Spacer()
        Button("Forget") { m.forgetTrustedIPhone() }.buttonStyle(.plain).foregroundStyle(blue)
      }.font(.system(size: 13, weight: .medium))
      Text(m.pairedName).font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.76)).lineLimit(1)
      detail("Your iPhone reconnects with one tap, no code. Forget it if you lose the phone.")
    }
    Divider()
    Text("Mac permissions").font(.headline)
    permission("Screen Recording", "display", m.screenOK) { m.permissions(false) }
    permission("Accessibility", "accessibility", m.accessOK) { m.permissions(true) }
    Divider()
    Button { trustedDevices = true } label: {
      HStack {
        Label("Trusted control devices", systemImage: "lock.shield")
        Spacer()
        Image(systemName: "chevron.right")
      }.font(.system(size: 13, weight: .medium)).contentShape(Rectangle())
    }.buttonStyle(.plain)
    Divider()
    Button { advanced = true } label: {
      HStack {
        Label("Advanced", systemImage: "slider.horizontal.3")
        Spacer()
        Image(systemName: "chevron.right")
      }.font(.system(size: 13, weight: .medium)).contentShape(Rectangle())
    }.buttonStyle(.plain)
    Divider()
    Text("Pairhop by Hershey G").font(.system(size: 13, weight: .semibold))
    detail("Pairhop lets you see your Mac’s screens, show your phone camera and talk to Skydive from your phone. Skydive is a product of OpenAI. Pairhop is an independent project and is not affiliated with or endorsed by OpenAI.")
  }

  @ViewBuilder private var trustedControlDevices: some View {
    heading("Trusted control devices", "lock.shield")
    if m.pairhopRememberedDevices.isEmpty {
      detail("No devices remembered for remote control.")
    }
    ForEach(m.pairhopRememberedDevices.sorted(), id: \.self) { fingerprint in
      let name = "Device " + fingerprint.prefix(12).uppercased()
      HStack {
        Text(name).font(.system(size: 13))
        Spacer()
        Button("Revoke") { m.forgetPairhopDevice(fingerprint) }
          .accessibilityLabel("Revoke control for " + name)
      }
    }
  }

  private func permission(_ title: String, _ symbol: String, _ granted: Bool,
                          _ open: @escaping () -> Void) -> some View {
    Button(action: open) {
      HStack {
        Label(title, systemImage: symbol)
        Spacer()
        Text(granted ? "Allowed" : "Set up").foregroundStyle(granted ? Color.mint : blue)
        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
      }.font(.system(size: 13)).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }

  @ViewBuilder private var advancedSettings: some View {
    heading("Advanced", "slider.horizontal.3")
    setting("Use connected device as Mac mic",
      "Unmute on your phone or glasses to use its mic on your Mac. Mute to switch back.", $m.automatic)
      .disabled(m.voice)
    setting("Sync Skydive’s mic",
      "Unmute on your phone or glasses to start listening in Skydive. Mute to stop.", $m.autoListen)
      .disabled(m.voice || (m.pocket && m.connected))
    if m.pocket && m.connected { detail("Change Skydive sync after this session.") }
    else if m.voice { detail("Mute your device before changing voice settings.") }
    Divider()
    HStack {
      Button("Open Skydive  ⌃Space") { m.shortcut(false) }
      Button("Toggle voice  ⌃⌥Space") { m.shortcut(true) }
    }
    if !m.browser && !m.connected && !m.running {
      Divider()
      Text("Other ways to connect").font(.headline)
      Button("Pair from a browser on this Mac") { m.openPairhop() }
      if !m.poppedOut {
        Button("Use Pairhop XR or the iPhone app", action: openPairXR)
        if privatePairingBlocked { detail(pairXRBlockedMessage) }
      }
    }
  }

  private func openPairXR() {
    m.pairXR()
    privatePairingBlocked = !m.privateMode
    if m.privateMode {
      settings = false
      advanced = false
    }
  }
  private var pairXRBlockedMessage: String {
    if m.trustedListening && !m.trustedIdle {
      return "Your iPhone is reconnecting. Try again in a moment."
    }
    return "Pairhop XR is unavailable right now. Try again in a moment."
  }

  @ViewBuilder private var privateViewer: some View {
    HStack {
      Text("Private app sharing").font(.headline)
      Spacer()
      Text(m.status).foregroundStyle(.secondary)
      Toggle("Sharing", isOn: Binding(get: { m.running }, set: { m.share($0) })).labelsHidden()
    }
    Toggle("Share a second display", isOn: $m.shareSecondDisplay)
      .disabled(m.running || m.child != nil)
    detail("Any paired device can view your main display and the first extended display while this is on.")
    if m.paired && !m.running {
      detail("Turn on Sharing when you’re ready. Your iPhone stays paired and can reconnect when you return.")
    }
    if !m.running && !m.notice.isEmpty && m.notice != m.micRecoveryNotice { detail(m.notice) }
    if m.showsPrivateQR, let qr = m.qr {
      code(qr).frame(maxWidth: .infinity)
      detail("Scan in Pairhop XR or the iPhone app. This reusable invitation is private.")
      HStack(spacing: 14) {
        if m.privateInvitationCopied {
          Button("Clear clipboard copy") { m.clearCopiedPrivateInvitation() }
        } else {
          Button("Copy R1 invitation") { m.copyPrivateInvitation() }
        }
        Button("Done") { m.setPrivateQRVisible(false) }
      }
      detail("The copy stays on this Mac and clears after one minute. Use the QR on your glasses.")
    } else {
      Text(m.peer).fixedSize(horizontal: false, vertical: true)
      detail(m.address + "  " + m.delay)
      detail("Use the same Wi-Fi or a VPN that reaches this Mac.")
      meter
      if m.running {
        action("Pair a device", "qrcode") { m.setPrivateQRVisible(true) }.disabled(m.qr == nil)
      }
    }
    handoffButton
    if !m.connected && (m.paired || !m.running) {
      action(m.paired ? "Back to paired iPhone" : "Back to browser pairing", "chevron.left") {
        m.privateSharing(false)
      }
    }
  }

  @ViewBuilder private var handoffButton: some View {
    if let destination = m.deviceHandoffDestination {
      action(destination.button, "arrow.left.arrow.right") { m.requestDeviceHandoff() }
    }
  }

  private func heading(_ title: String, _ symbol: String) -> some View {
    Label(title, systemImage: symbol).font(.system(size: 17, weight: .semibold))
  }
  private func code(_ qr: NSImage) -> some View {
    Image(nsImage: qr).interpolation(.none).resizable().frame(width: 204, height: 204)
      .padding(17).background(.white, in: .rect(cornerRadius: 17))
      .accessibilityLabel("Private pairing QR code")
  }
  private func detail(_ text: String) -> some View {
    Text(text).font(.system(size: 13)).foregroundStyle(Color.white.opacity(0.76))
      .fixedSize(horizontal: false, vertical: true)
  }
  private func setting(_ title: String, _ explanation: String, _ value: Binding<Bool>) -> some View {
    HStack(alignment: .top, spacing: 14) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.system(size: 14, weight: .semibold))
        detail(explanation)
      }.frame(maxWidth: .infinity, alignment: .leading)
      Toggle(title, isOn: value).labelsHidden().accessibilityLabel(title).accessibilityHint(explanation)
    }
  }
  func action(_ title: String, _ icon: String, _ perform: @escaping () -> Void) -> some View {
    Button(action: perform) {
      Label(title, systemImage: icon).font(.headline).frame(maxWidth: .infinity)
        .padding(.vertical, 11).background(Color(red: 0.04, green: 0.36, blue: 0.8), in: .capsule)
    }.buttonStyle(.plain)
  }
}
