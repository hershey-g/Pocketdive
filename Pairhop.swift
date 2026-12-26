// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import VisionKit

let ocean = Color(red: 0.32, green: 0.68, blue: 1)
let ink = Color(red: 0.05, green: 0.098, blue: 0.17)
let panel = Color.white.opacity(0.065)
let args = CommandLine.arguments
@main struct Pairhop: App {
  // A Live Activity left over from a killed process has no session behind it.
  init() { PairhopLive.cleanup() }
  var body: some Scene { WindowGroup { Home().preferredColorScheme(.dark) } }
}
/// Indeterminate bar for connection waits. The text beside it says what is happening.
struct LoadingBar: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    GeometryReader { proxy in
      let width = proxy.size.width
      let segment = Capsule().fill(ocean).frame(width: width * 0.4)
      if reduceMotion {
        segment.offset(x: width * 0.3)
      } else {
        TimelineView(.animation) { context in
          let step = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
          segment.offset(x: width * (1.4 * step - 0.4))
        }
      }
    }
    .frame(maxWidth: 220).frame(height: 4)
    .background(ocean.opacity(0.2)).clipShape(Capsule())
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }
}

/// What a session's Live Activity says. Fixed app text only: no names, addresses or codes.
struct LiveState: Equatable {
  var owner: AnyHashable
  var status: String
  var connecting = false
  var micOn = false
}

/// One session's Live Activity. Only a change is sent, so frames never update it.
@MainActor final class LiveSlot {
  private var live: PairhopLive?
  private var shown: LiveState?

  /// Nil ends the activity. A new one only starts in the foreground, so a late callback
  /// can't bring back one that ended while the app was away.
  func sync(_ state: LiveState?, foreground: Bool, onMute: @escaping () -> Void, onEnd: @escaping () -> Void) {
    guard let state else { return end() }
    if shown?.owner != state.owner { end() }
    guard state != shown, live != nil || foreground else { return }
    let activity = live ?? PairhopLive()
    live = activity
    shown = state
    activity.show(state.status, connecting: state.connecting, micOn: state.micOn, onMute: onMute, onEnd: onEnd)
  }

  func end() {
    live?.end()
    live = nil
    shown = nil
  }
}

// Use the installed icon so the home screen always matches the launcher.
private struct PairhopIcon: View {
  private static let icon: UIImage? = {
    let icons = Bundle.main.object(forInfoDictionaryKey: "CFBundleIcons") as? [String: Any]
    let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
    let files = primary?["CFBundleIconFiles"] as? [String]
    return files?.first.flatMap { UIImage(named: $0) }
  }()

  var body: some View {
    Group {
      if let icon = Self.icon {
        Image(uiImage: icon).resizable()
      } else {
        Image(systemName: "display").resizable()
      }
    }.scaledToFit().accessibilityHidden(true)
  }
}

struct MicLabel: View {
  let on: Bool
  var bluetoothOnly = false
  var unavailable: String? = nil

  var body: some View {
    let state = on ? "Mic on" : "Mic off"
    Label(state, systemImage: on ? "mic.fill" : "mic.slash.fill")
      .lineLimit(1)
      .accessibilityLabel(state)
      .accessibilityHint(unavailable ?? (on ? "Turns the mic off" :
        bluetoothOnly ? "Turns the Bluetooth mic on" : "Turns the mic on"))
  }
}

private struct ComputerIcon: View {
  let mac: Bool
  private let silver = LinearGradient(colors: [.gray, .white, .gray], startPoint: .leading, endPoint: .trailing)

  var body: some View {
    VStack(spacing: 0) {
      ZStack {
        if mac {
          LinearGradient(colors: [.indigo, .pink, .orange], startPoint: .topLeading, endPoint: .bottomTrailing)
          Image(systemName: "apple.logo").font(.system(size: 23)).foregroundStyle(.white)
          Capsule().fill(.black).frame(width: 13, height: 5).frame(maxHeight: .infinity, alignment: .top)
        } else {
          LinearGradient(colors: [Color.blue, .indigo, .black], startPoint: .topLeading, endPoint: .bottomTrailing)
          Grid(horizontalSpacing: 1.5, verticalSpacing: 1.5) {
            ForEach(0..<2) { _ in
              GridRow {
                Rectangle()
                Rectangle()
              }
            }
          }.frame(width: 21, height: 21).foregroundStyle(.white)
        }
      }
      .frame(width: mac ? 76 : 84, height: 49)
      .clipShape(.rect(cornerRadius: 3)).padding(3)
      .background(.black, in: .rect(cornerRadius: 6))
      .overlay(RoundedRectangle(cornerRadius: 6).stroke(.gray))
      if mac {
        UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6)
          .fill(silver).frame(width: 100, height: 5)
          .overlay(alignment: .top) { Capsule().fill(.gray).frame(width: 18, height: 2) }
      } else {
        Rectangle().fill(silver).frame(width: 12, height: 9)
        Capsule().fill(silver).frame(width: 40, height: 4)
      }
    }.frame(width: 100, height: 74).accessibilityHidden(true)
  }
}

struct Home: View {
  @StateObject var link = Link()
  @StateObject private var lens = MetaLens()
  @State private var framing = PrivateFraming()
  @State private var snapshotAt: Date?
  @State private var zoomTick = 0
  @State private var sideways = false
  @State private var menu: MenuViewer?
  @State private var privateLive = LiveSlot()
  @State private var cameraHelp = false
  @State var pair = false
  @State var scan = false
  @State var code = ""
  @State var remove: Peer?
  @State private var computerPath = NavigationPath()
  @State var privacy = false
  @State private var trusted = Home.savedTrusted()
  @State private var trustedName = MenuNames.fallbackMac
  @State private var trustedDetail: String?
  @AppStorage("startWithMic") private var startWithMic = true
  @State private var trustedStart: UUID?
  private var connecting: Bool { trustedStart != nil }
  @State private var forgetMac = false
  @State private var trustNotice = ""
  @Environment(\.scenePhase) var phase
  private var computerList: some View {
    NavigationStack(path: $computerPath) {
      devices.background(ink.ignoresSafeArea())
        .navigationDestination(for: Computer.self) { computer in
          switch computer {
          case .trustedMac:
            if trusted { computerDetails(nil) }
          case .saved(let id):
            if let peer = link.list.first(where: { $0.id == id }) { computerDetails(peer) }
          }
        }
    }
    .onDisappear { computerPath = NavigationPath() }
  }

  private var content: some View {
    ZStack {
      ink.ignoresSafeArea()
      if let menu {
        MenuScreen(viewer: menu, close: closeMenu) {
          closeMenu()
          pair = true
        }
      } else if let p = link.selected {
        session(p)
      } else {
        computerList
      }
      if privacy { ink.ignoresSafeArea() }
    }
    .onChange(of: privateLiveState) { syncPrivateLive() }
  }

  /// The private R1 session's activity. R1 never confirms listening, so it only reports the mic.
  private var privateLiveState: LiveState? {
    guard link.selected != nil, let session = link.sessionID else { return nil }
    var state = LiveState(owner: session, status: "", micOn: link.speaking)
    if link.status.hasPrefix("Reconnecting") {
      state.status = "Reconnecting"
    } else if link.status == "Connecting" {
      state.status = "Connecting"
    } else if link.image == nil {
      state.status = "Waiting for the screen"
    } else {
      state.status = link.speaking ? "Connected. Mic on" : "Connected. Mic muted"
      return state
    }
    state.connecting = true
    return state
  }

  private func syncPrivateLive() {
    let id = link.sessionID
    privateLive.sync(privateLiveState, foreground: phase == .active,
      onMute: { [weak link = self.link] in
        guard let link, link.sessionID == id else { return }
        link.mute()
      },
      onEnd: { [weak link = self.link] in
        guard let link, link.sessionID == id else { return }
        stopLens()
        link.close()
        privateLive.end()
      })
  }

  var body: some View {
    content.buttonStyle(.plain).tint(ocean)
      .onChange(of: phase) { sceneChanged() }
      .onOpenURL { lens.handleURL($0) }
      .onChange(of: lens.active) {
        link.mute()
        link.metaActive = lens.active
        if !lens.active { snapshotAt = nil }
      }
      .onChange(of: lens.status) {
        if lens.status != "Sending snapshot" && lens.status != "Snapshot sent" { snapshotAt = nil }
      }
      .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
        clearLensContent()
      }
      .onChange(of: link.selected) {
        if link.selected == nil { sideways = false }
      }
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
        link.routeChanged()
      }
      .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification))
    { notification in
      guard let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
        type == AVAudioSession.InterruptionType.began.rawValue else { return }
      link.mute()
      menu?.stopTalking()
    }
      .sheet(
        isPresented: $pair,
        onDismiss: {
          code = ""
          scan = false
          cameraHelp = false
        }
      ) { pairing }
      .alert(
        "Pairhop", isPresented: Binding(get: { !link.alert.isEmpty && !Home.hidesAlerts }, set: { _ in link.alert = "" })
      ) {
        Button("OK") { link.alert = "" }
      } message: {
        Text(link.alert)
      }
      .confirmationDialog(
        "Forget this computer?",
        isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
        presenting: remove
      ) { p in
        Button("Forget " + p.name, role: .destructive) {
          computerPath = NavigationPath()
          link.save(link.list.filter { $0.id != p.id })
        }
      }
      .alert(
        "Pairhop", isPresented: Binding(get: { !trustNotice.isEmpty }, set: { _ in trustNotice = "" })
      ) {
        Button("OK") { trustNotice = "" }
      } message: {
        Text(trustNotice)
      }
      .confirmationDialog("Forget this Mac?", isPresented: $forgetMac, titleVisibility: .visible) {
        Button("Forget this Mac", role: .destructive) { forgetTrustedMac() }
      } message: {
        Text("Your iPhone will need a fresh QR and code to pair with it again.")
      }
      .task {
        link.onConnectionLoss = { [weak lens = self.lens] in lens?.stop() }
        link.onDisplayInvalidated = { [weak lens = self.lens] in
          if lens?.live == true {
            lens?.stopLive()
          } else {
            lens?.clear()
          }
        }
        link.micSceneChanged(phase == .active ? .active : phase == .background ? .background : .inactive)
        refreshTrusted()
        if phase == .active {
          restoreMenu()
          menu?.resume()
        }
        #if targetEnvironment(simulator)
          if let s = args.last, let p = Peer(s), p.ip == "127.0.0.1" { link.connect(p) }
        #endif
        #if DEBUG
          // A menu QR link passed at launch by Xcode or devicectl, for testing without a camera.
          if let s = args.last, let invite = MenuInvite(s) {
            connectMenu(invite)
          }
        #endif
      }
  }
  private func sceneChanged() {
    if phase == .background { trustedStart = nil }
    #if DEBUG
      print("[menu] scene", phase)
    #endif
    let scene: MenuScene = phase == .active ? .active : phase == .background ? .background : .inactive
    menu?.scene = scene
    link.micSceneChanged(phase == .active ? .active : phase == .background ? .background : .inactive)
    let plan = MenuPairingLifecycle.plan(scene: scene, pairing: menu?.pairingPhase ?? .idle)
    privacy = plan.coverScreen
    if phase != .active { clearLensContent() }
    if plan.stopCapture {
      link.stopTouchControl()
      // The menu viewer releases granted control itself and keeps a pending request (MenuViewer.scene).
      menu?.stopForSceneChange()
      menu?.endCamera(notice: nil, tellMac: true)
    }
    // A pairing waiting for its code stays connected (the viewer holds a background task).
    if plan.holdBackgroundTask { menu?.noteAway() }
    if plan.closeLink {
      link.close()
      stopLens()
    }
    if plan.suspendViewer { menu?.enterBackground() }
    if phase == .active {
      refreshTrusted()
      restoreMenu()
      menu?.resume()
    }
    // SwiftUI may not redraw in the background, so a closed link ends its activity here.
    syncPrivateLive()
  }

  private func restoreMenu() {
    guard menu == nil, link.selected == nil, let grant = Vault.recovery() else { return }
    adopt(MenuViewer(grant, restoring: true))
  }

  /// Shows a new menu session. Its Live Activity's End does what the End button does.
  private func adopt(_ viewer: MenuViewer) {
    viewer.onEndRequested = { [weak viewer] in
      if let viewer, menu === viewer { closeMenu() } else { viewer?.close() }
    }
    menu = viewer
  }

  private func closeMenu() {
    menu?.close()
    menu = nil
    // Back home right away: the trusted Mac (saved or forgotten during the session) decides the card.
    refreshTrusted()
  }

  /// Whether a trusted Mac is saved. Debug builds can fake it for simulator screenshots.
  static func savedTrusted() -> Bool {
    #if DEBUG
      switch shot {
      case "home-trusted", "home-trusted-long", "home-trusted-bare": return true
      case "home-empty": return false
      default: break
      }
    #endif
    return Vault.hasTrusted()
  }

  #if DEBUG
    /// Simulator screenshots of home: "-pdshot home-trusted|home-trusted-long|home-trusted-bare|home-empty".
    /// Synthetic name and details only. Nothing is written to the Keychain or to the saved Mac's name.
    static var shot: String? {
      guard let i = args.firstIndex(of: "-pdshot"), i + 1 < args.count else { return nil }
      return args[i + 1]
    }
  #endif

  /// Debug home screenshots hide the simulator's "Unlock the phone" Keychain alert, which has no passcode.
  static var hidesAlerts: Bool {
    #if DEBUG
      return shot?.hasPrefix("home-") == true
    #else
      return false
    #endif
  }

  /// The saved Mac's trust, name and last connection, for the card. Display only.
  private func refreshTrusted() {
    trusted = Home.savedTrusted()
    #if DEBUG
      switch Home.shot {
      case "home-trusted":
        trustedName = "Studio Mac"
        trustedDetail = MenuTrust.lastConnectedLine(
          time: Calendar.current.date(bySettingHour: 13, minute: 45, second: 0, of: .now), route: .local, now: .now,
          calendar: .current, locale: .current)
        return
      case "home-trusted-long":
        trustedName = "Hershey Goldberger\u{2019}s Very Long MacBook Pro With A Name That Keeps Going"
        trustedDetail = MenuTrust.lastConnectedLine(
          time: Calendar.current.date(byAdding: .day, value: -1, to: .now), route: .internet, now: .now,
          calendar: .current, locale: .current)
        return
      case "home-trusted-bare":
        trustedName = MenuNames.fallbackMac
        trustedDetail = nil
        return
      case "home-empty":
        trustedName = MenuNames.fallbackMac
        trustedDetail = nil
        return
      default: break
      }
    #endif
    let id = trusted ? Vault.trustedID() : nil
    trustedName = MenuTrustedName.shown(trustedID: id)
    trustedDetail = MenuTrustedName.detail(trustedID: id)
  }

  /// One tap: Face ID unlocks the trusted invite, then it reconnects like a restored session.
  private func connectTrusted() {
    guard !connecting else { return }
    let attempt = UUID()
    trustedStart = attempt
    let enableMic = startWithMic
    Task {
      let result = await Task.detached { Vault.readTrusted() }.value
      guard trustedStart == attempt else { return }
      trustedStart = nil
      switch result {
      case .found(let invite):
        stopLens()
        link.close()
        closeMenu()
        pair = false
        let viewer = MenuViewer(invite, restoring: true, trusted: true, startWithMic: enableMic)
        adopt(viewer)
        if phase == .active { viewer.resume() }
      case .missing:
        refreshTrusted()
        trustNotice = "No Mac is saved on this iPhone. Scan a QR to pair."
      case .cancelled:
        break
      case .failed:
        trustNotice = "Couldn't unlock your saved Mac. Try again."
      }
    }
  }

  /// Best effort: tell the Mac to forget this phone, then delete the saved Mac either way. If
  /// Face ID is cancelled or fails, or the Mac can't be told, it is still forgotten here and the
  /// notice says to use Forget on the Mac too.
  private func forgetTrustedMac() {
    Task {
      let result = await Task.detached { Vault.readTrusted(reason: "Forget this Mac") }.value
      var told = false
      if case .found(let invite) = result { told = await MenuSignaling(invite: invite).revoke() }
      computerPath = NavigationPath()
      Vault.clearTrusted()
      refreshTrusted()
      var alreadyGone = false
      if case .missing = result { alreadyGone = true }
      if !told && !alreadyGone { trustNotice = MenuTrust.forgetUnsentMessage }
    }
  }

  private func connectMenu(_ invite: MenuInvite) {
    stopLens()
    link.close()
    closeMenu()
    pair = false
    let viewer = MenuViewer(invite)
    adopt(viewer)
    if phase == .active { viewer.resume() }
  }

  var pairing: some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack {
        Text("Pair a computer").font(.title.bold())
        Spacer()
        Button("Close") { pair = false }
      }
      if scan {
        Scan {
          if let invite = MenuInvite($0) {
            connectMenu(invite)
          } else {
            code = $0
          }
          scan = false
        }.clipShape(.rect(cornerRadius: 22))
        Button("Enter manually") { scan = false }
      } else {
        Text(
          "Open Pairhop in your Mac menu bar and scan its QR. For a private Wi-Fi or VPN connection, you can also scan or paste an R1 invitation."
        )
        .foregroundStyle(.secondary)
        if DataScannerViewController.isSupported {
          Button {
            Task {
              if await AVCaptureDevice.requestAccess(for: .video),
                DataScannerViewController.isAvailable
              {
                scan = true
              } else {
                cameraHelp = true
              }
            }
          } label: {
            Label("Scan QR code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity)
              .padding().background(panel, in: .capsule)
          }
        }
        if cameraHelp {
          Text("Camera unavailable. Paste a pairing link instead.").foregroundStyle(.orange)
        }
        // Away from the Mac: tap Copy link in its menu (over Jump Desktop or
        // any remote session that shares the clipboard), then paste here.
        // PasteButton reads the clipboard without the iOS paste prompt.
        PasteButton(payloadType: String.self) { items in
          let pasted = (items.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
          Task { @MainActor in
            code = pasted
            if let invite = MenuInvite(pasted) { connectMenu(invite) }
          }
        }.buttonBorderShape(.capsule).tint(ocean).labelStyle(.titleAndIcon)
        SecureField("Paste QR link or R1 invitation", text: $code).autocorrectionDisabled()
          .textInputAutocapitalization(.never).padding().background(
            panel, in: .rect(cornerRadius: 14))
        if let invite = MenuInvite(code) {
          Button { connectMenu(invite) } label: {
            Text("Connect to Mac").bold().frame(maxWidth: .infinity).padding().background(
              ocean, in: .capsule
            ).foregroundStyle(ink)
          }
        } else if let p = Peer(code) {
          Text(p.name + " · " + p.ip).font(.headline)
          Text("Only pair a computer you trust.").foregroundStyle(.secondary)
          Button {
            link.add(code)
            pair = false
          } label: {
            Text("Save computer").bold().frame(maxWidth: .infinity).padding().background(
              ocean, in: .capsule
            ).foregroundStyle(ink)
          }
        } else if !code.isEmpty {
          Text("Use the link from your Mac menu QR or a private R1 invitation.").foregroundStyle(.orange)
        }
        Spacer()
      }
    }.padding(24).padding(.top, 12).presentationDragIndicator(.visible)
  }
  private enum Computer: Hashable {
    case trustedMac
    case saved(Data)
  }

  // Keep credentials out of the navigation path. Look up the current record when opening details.
  private func computerRow(_ peer: Peer?) -> some View {
    let mac = peer == nil || peer?.os == "darwin"
    let name = peer?.name ?? trustedName
    let detail = peer == nil ? trustedDetail : peer?.ip
    return NavigationLink(value: peer.map { Computer.saved($0.id) } ?? .trustedMac) {
      HStack(spacing: 14) {
        ComputerIcon(mac: mac)
        VStack(alignment: .leading, spacing: 6) {
          Text(name).font(.headline).lineLimit(2)
          Text(mac ? "macOS" : "Windows").font(.subheadline).foregroundStyle(.secondary)
          if let detail {
            Text(detail).font(.caption).foregroundStyle(ocean).lineLimit(2)
          }
        }
        Spacer(minLength: 0)
        Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.footnote.bold())
      }.padding(16).frame(minHeight: 116).background(panel, in: .rect(cornerRadius: 22))
    }.contextMenu { forgetButton(peer) }
  }

  private func computerDetails(_ peer: Peer?) -> some View {
    let mac = peer == nil || peer?.os == "darwin"
    let name = peer?.name ?? trustedName
    let detail = peer == nil ? trustedDetail : peer?.ip
    return ScrollView {
      VStack(spacing: 18) {
        ComputerIcon(mac: mac).scaleEffect(1.6).frame(height: 135)
        Text(name).font(.title.bold()).multilineTextAlignment(.center)
        Text(mac ? "macOS" : "Windows").foregroundStyle(.secondary)
        if let detail { Text(detail).font(.subheadline).foregroundStyle(ocean) }
        Toggle(isOn: $startWithMic) {
          Label("Start with mic on", systemImage: startWithMic ? "mic.fill" : "mic.slash.fill")
        }
        .tint(ocean).disabled(connecting)
        Button {
          if let peer { link.connect(peer, startWithMic: startWithMic) } else { connectTrusted() }
        } label: {
          HStack {
            if connecting { ProgressView().tint(ink) }
            else { Image(systemName: peer == nil ? "faceid" : "play.fill") }
            Text(MenuTrust.connectLabel)
          }.font(.title3.bold()).frame(maxWidth: .infinity).padding()
            .foregroundStyle(ink).background(ocean, in: .capsule)
        }.disabled(connecting)
        if peer == nil {
          Button("Pair again") { pair = true }.foregroundStyle(ocean).frame(minHeight: 44)
        }
        forgetButton(peer).foregroundStyle(.red).frame(minHeight: 44)
      }.padding(22)
    }
    .background(ink.ignoresSafeArea())
    .onDisappear { trustedStart = nil }
    .navigationTitle("Computer").navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
  }

  private func forgetButton(_ peer: Peer?) -> some View {
    Button(peer == nil ? MenuTrust.forgetLabel : "Forget computer", role: .destructive) {
      if let peer { remove = peer } else { forgetMac = true }
    }
  }

  var devices: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 14) {
        PairhopIcon().frame(width: 60, height: 60).clipShape(.rect(cornerRadius: 14))
        VStack(alignment: .leading, spacing: 4) {
          Text("Pairhop").font(.system(size: 27, weight: .bold, design: .rounded))
          Text("Pair once. Hop anywhere.").font(.footnote.weight(.medium)).foregroundStyle(.secondary)
          Text("by Hershey G").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
        }
      }
      HStack {
        Text("Computers").font(.title.bold()).tracking(-1)
        Spacer()
        Button { pair = true } label: {
          Image(systemName: "plus").bold().frame(width: 44, height: 44).background(panel, in: .circle)
        }.accessibilityLabel("Pair computer")
      }.padding(.top, 20)
      Text(MenuTrust.homeSubtitle(trusted: trusted, savedCount: link.list.count))
        .font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 12)
      ScrollView {
        VStack(spacing: 14) {
          if MenuTrust.home(hasTrusted: trusted, hasSession: menu != nil || link.selected != nil) == .connect {
            computerRow(nil)
          }
          if link.list.isEmpty && trusted == false {
            VStack(spacing: 20) {
              HStack(spacing: 6) {
                ComputerIcon(mac: true)
                ComputerIcon(mac: false)
              }.padding(.top, 8)
              Text("Connect your first computer").font(.title3.bold())
              Text("Connect over Wi-Fi or a private VPN to see your computer and talk to it.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(
                  .horizontal, 14)
            }.padding(.bottom, 20)
          }
          ForEach(link.list) { peer in computerRow(peer) }
          Button {
            pair = true
          } label: {
            if trusted || !link.list.isEmpty {
              Label("Pair a computer", systemImage: "plus.circle").font(.subheadline.weight(.semibold)).frame(
                maxWidth: .infinity
              ).padding(.vertical, 12).foregroundStyle(ocean).background(panel, in: .capsule)
            } else {
              Label("Pair a computer", systemImage: "plus.circle").font(.headline).frame(
                maxWidth: .infinity
              ).padding().foregroundStyle(ink).background(ocean, in: .capsule)
            }
          }
        }.padding(.top, 12)
      }
      if !link.list.isEmpty || lens.active {
        HStack {
          Button(lens.active ? "Disconnect glasses" : "Connect glasses") {
            if lens.active { stopLens() } else { lens.connect() }
          }.font(.subheadline.weight(.semibold)).foregroundStyle(ocean).frame(minHeight: 44)
          if !lens.status.isEmpty {
            Text(lens.status).font(.footnote).foregroundStyle(.secondary)
          }
        }
      }
      Label("Private network · iPhone app", systemImage: "lock.fill").font(.footnote).foregroundStyle(
        .secondary
      ).frame(maxWidth: .infinity).padding()
    }.padding(.horizontal, 20).padding(.top, 10)
      .navigationTitle("Computers").toolbar(.hidden, for: .navigationBar)
  }
  private func clearLensContent() {
    snapshotAt = nil
    if lens.live {
      lens.stopLive()
    } else {
      lens.clear()
    }
  }

  private func startLive(for key: PrivateFraming.Key) {
    guard phase == .active, lens.canPresent, let current = link.image else { return }
    // Wait for the first new frame after the tap. Holding only a weak reference
    // to the last frame avoids keeping a second full-resolution desktop image.
    weak var lastFrame = current
    if lens.startLive({ [weak link = self.link, weak framing = self.framing] in
      guard UIApplication.shared.applicationState == .active,
        let link, link.selected?.id == key.peer, link.display == key.display,
        let current = link.image, current !== lastFrame,
        let crop = framing?.crop(for: key, frame: current) else { return nil }
      lastFrame = current
      return crop
    }) {
      snapshotAt = nil
    }
  }

  private func stopLens() {
    snapshotAt = nil
    link.metaActive = false
    lens.stop()
  }

  func session(_ p: Peer) -> some View {
    GeometryReader { proxy in
      let rotate = sideways && proxy.size.height > proxy.size.width
      sessionContent(p)
        .frame(width: rotate ? proxy.size.height : proxy.size.width,
               height: rotate ? proxy.size.width : proxy.size.height)
        .rotationEffect(.degrees(rotate ? 90 : 0))
        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
    }
  }

  private func sessionContent(_ p: Peer) -> some View {
    let key = PrivateFraming.Key(peer: p.id, display: link.display)
    let touch: ((TouchAction) -> Void)?
    if link.touchControl.isGranted {
      touch = { action in link.sendTouch(action) }
    } else {
      touch = nil
    }
    return VStack(spacing: 8) {
      HStack {
        Text(p.name).font(.headline).lineLimit(1)
        Spacer()
        Button("Disconnect") {
          stopLens()
          link.close()
        }.foregroundStyle(ocean).frame(minHeight: 44)
      }
      if link.displayCount == 2 {
        HStack(spacing: 8) {
          ForEach(PrivateDisplay.allCases) { display in
            Button(display.label) {
              link.selectDisplay(display)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(link.display == display ? ocean.opacity(0.30) : panel, in: .capsule)
            .accessibilityAddTraits(link.display == display ? .isSelected : [])
          }
        }
      }
      ZStack {
        Color.black
        if let frame = link.image {
          RemoteCanvas(
            frame: frame, zoomTick: zoomTick, onDetail: link.setDetail,
            onTouch: touch,
            framing: framing, framingKey: key
          ).id(key)
        } else {
          VStack(spacing: 8) {
            Text(link.status.isEmpty ? "Loading display" : link.status)
              .font(.footnote).foregroundStyle(.secondary)
            LoadingBar()
          }
        }
      }.clipShape(.rect(cornerRadius: 12))
      HStack {
        Button {
          link.toggle()
        } label: {
          MicLabel(on: link.speaking, bluetoothOnly: lens.active)
            .foregroundStyle(link.speaking ? .mint : .white)
        }
        .keyboardShortcut(.space, modifiers: [.control, .option])
        .disabled(link.image == nil).frame(minHeight: 44)
        Spacer()
        Button {
          zoomTick += 1
        } label: {
          Label("Zoom", systemImage: "plus.magnifyingglass")
        }.disabled(link.image == nil).frame(minHeight: 44)
        Menu {
          Button(sideways ? "Upright view" : "Landscape view") { sideways.toggle() }
          if lens.active {
            Button("Disconnect glasses") { stopLens() }
          }
          if !lens.active && !link.speaking && link.image != nil {
            Button("Turn on Bluetooth mic") {
              link.toggle(bluetoothOnly: true)
            }
          }
          if link.touchControlAvailable {
            Button(link.touchControl.title) { link.toggleTouchControl() }
          }
          if link.displayRequests.ready {
            ForEach(PrivateDisplayRequests.Kind.allCases, id: \.self) { kind in
              Button(kind.label) { link.requestDisplay(kind) }
                .disabled(link.displayRequests.pending != nil || link.touchControl != .viewOnly)
            }
          }
        } label: {
          Label("Viewer options", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            .frame(width: 44, height: 44)
        }
      }
      if link.touchControl != .viewOnly {
        TouchControlButton(mode: link.touchControl, toggle: link.toggleTouchControl)
      }
      if lens.active && !link.speaking {
        Text("Bluetooth mic required").font(.footnote).foregroundStyle(.secondary)
      } else if !link.inputRoute.isEmpty {
        Text("Mic: " + link.inputRoute).font(.footnote).foregroundStyle(.secondary)
      }
      if !link.displayRequests.notice.isEmpty {
        Text(link.displayRequests.notice).font(.footnote).foregroundStyle(.secondary)
      }
      HStack {
        if lens.active {
          if lens.live {
            Button("Stop live") { lens.stopLive() }
              .foregroundStyle(.orange)
            Spacer()
            if lens.liveFPS > 0 {
              Text("\(lens.liveFPS, format: .number.precision(.fractionLength(1))) sends/s")
                .foregroundStyle(.secondary)
            }
          } else {
            Button("Start live") { startLive(for: key) }
              .disabled(link.image == nil || !lens.canPresent)
            Spacer()
            if link.display != .both {
              Button(snapshotAt == nil ? "Show on glasses" : "Refresh snapshot") {
                guard phase == .active, UIApplication.shared.applicationState == .active,
                  lens.canPresent, let frame = link.image, let image = framing.crop(for: key, frame: frame),
                  lens.show(image) else { return }
                snapshotAt = .now
              }
              .disabled(link.image == nil || !lens.canPresent)
            }
          }
        } else {
          Button("Connect glasses") { lens.connect() }
          Spacer()
        }
      }.font(.subheadline.weight(.semibold)).foregroundStyle(ocean).frame(minHeight: 44)
      if let snapshotAt {
        snapshotAge(since: snapshotAt)
      }
      if !lens.status.isEmpty {
        Text(lens.status).font(.footnote).foregroundStyle(.secondary)
      }
    }
    .padding(.horizontal, 16).frame(maxWidth: 900).padding(.bottom, 8)
  }
  private func snapshotAge(since time: Date) -> some View {
    TimelineView(.periodic(from: time, by: 1)) { context in
      let age = max(0, Int(context.date.timeIntervalSince(time)))
      let stale = age >= 15
      let message = "Snapshot requested \(age)s ago" + (stale ? " · Stale" : "")
      Text(message).font(.footnote).foregroundStyle(stale ? Color.orange : Color.secondary)
    }
  }

}

@MainActor final class PrivateFraming {
  struct Key: Hashable {
    let peer: Data
    let display: PrivateDisplay
  }

  struct Position {
    let zoom: CGFloat
    let center: CGPoint
  }

  var positions: [Key: Position] = [:]
  weak var canvas: DesktopScroll?
  func crop(for key: Key, frame: UIImage) -> UIImage? {
    guard let canvas, canvas.framingKey == key, canvas.picture.image === frame,
      let source = frame.cgImage else { return nil }
    // Update the image geometry before cropping if a new aspect ratio just arrived.
    canvas.layoutIfNeeded()
    let picture = canvas.picture
    guard let pixels = PrivateCrop.pixels(
      visible: canvas.convert(canvas.bounds, to: picture), imageBounds: picture.bounds,
      imagePixels: CGSize(width: source.width, height: source.height)),
      let crop = source.cropping(to: pixels) else { return nil }
    let size = PrivateCrop.lensSize(for: pixels.size)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    format.preferredRange = .standard
    return UIGraphicsImageRenderer(size: size, format: format).image { _ in
      UIImage(cgImage: crop).draw(in: CGRect(origin: .zero, size: size))
    }
  }
}

struct TouchControlButton: View {
  let mode: TouchControlMode
  let toggle: () -> Void
  var body: some View {
    Button(action: toggle) {
      Label(mode.title, systemImage: mode.isGranted ? "cursorarrow.click" : "cursorarrow")
        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
        .padding(.horizontal, 12).frame(minHeight: 44)
        .background(mode.isGranted ? Color.blue : Color(white: 0.14), in: Capsule())
    }
    .accessibilityHint(mode == .requesting ? "Approve the request on your Mac" :
      mode == .viewOnly ? "Request permission on the Mac to click, drag and scroll" : "")
  }
}

struct TouchPoint {
  let x: Int
  let y: Int

  init?(_ position: CGPoint, within bounds: CGRect) {
    guard bounds.width > 0, bounds.height > 0, position.x.isFinite, position.y.isFinite,
      position.x >= bounds.minX, position.x <= bounds.maxX,
      position.y >= bounds.minY, position.y <= bounds.maxY
    else { return nil }
    x = Int(((position.x - bounds.minX) / bounds.width * 10_000).rounded())
    y = Int(((position.y - bounds.minY) / bounds.height * 10_000).rounded())
  }
}

enum TouchAction {
  case tap(TouchPoint)
  case drag(TouchPoint, TouchPoint)
  case scroll(TouchPoint, Int)
  /// Moves the Mac pointer without pressing anything.
  case move(TouchPoint)

  func command(display: Int) -> String {
    switch self {
    case .tap(let point): return "tap \(display) \(point.x) \(point.y)"
    case .drag(let start, let end): return "drag \(display) \(start.x) \(start.y) \(end.x) \(end.y)"
    case .scroll(let point, let lines): return "scroll \(display) \(point.x) \(point.y) \(lines)"
    case .move(let point): return "move \(display) \(point.x) \(point.y)"
    }
  }
}

/// Paces pointer commands. The Mac drops commands that arrive close together, so moves coalesce
/// to the latest spot at about 20 Hz and a tap, drag or scroll waits out the gap after a move.
struct PointerPacer {
  static let interval = 0.05
  private var sent = -Double.infinity
  private var action: String?
  private var move: (command: String, due: Double)?

  mutating func offer(_ command: String, isMove: Bool, now: Double) {
    if isMove {
      // The first move of a swipe waits so a second finger can cancel it. While moving, keep the
      // 20 Hz beat from the last send. Newer spots never postpone a waiting one.
      let moving = now - sent < 2 * Self.interval
      move = (command, move?.due ?? (moving ? sent + Self.interval : now + Self.interval))
    } else {
      // The action carries its own position, so an older waiting move is obsolete.
      action = command
      move = nil
    }
  }

  /// Seconds until the next command may go out. Nil when nothing is waiting.
  func wait(now: Double) -> Double? {
    let open = sent + Self.interval
    if action != nil { return max(0, open - now) }
    if let move { return max(0, max(open, move.due) - now) }
    return nil
  }

  mutating func take(now: Double) -> String? {
    guard let delay = wait(now: now), delay <= 0.001 else { return nil }
    sent = now
    if let command = action {
      action = nil
      return command
    }
    defer { move = nil }
    return move?.command
  }

  mutating func cancelMove() { move = nil }
  mutating func clear() {
    action = nil
    move = nil
  }
}

// Aiming aids are drawn on this phone only. Neither one sends input.
enum AimRing {
  /// Wide enough to show around a fingertip.
  static let diameter: CGFloat = 88
  static let linger = 0.6
  static let fade = 0.35

  /// The ring's spot in image coordinates, or nil when it must stay hidden.
  static func spot(_ point: CGPoint, image: CGRect, touches: Int, controlled: Bool) -> CGPoint? {
    guard !controlled, touches == 1, TouchPoint(point, within: image) != nil else { return nil }
    return point
  }
}

enum PointerArrow {
  static let size = CGSize(width: 24, height: 36)
  static let outline: CGFloat = 3
  /// The tip is at the origin, so it lands on the aimed point.
  static let points = [(0, 0), (0, 30), (7, 24), (13, 36), (19, 33), (13, 22), (24, 22)]
    .map { CGPoint(x: $0.0, y: $0.1) }

  static func frame(tip: CGPoint) -> CGRect { CGRect(origin: tip, size: size) }

  /// -1 on an axis mirrors the arrow inward there, so the far edge of the viewport can't clip it.
  static func mirror(tip: CGPoint, in viewport: CGRect) -> CGPoint {
    CGPoint(x: tip.x + size.width + outline > viewport.maxX ? -1 : 1,
      y: tip.y + size.height + outline > viewport.maxY ? -1 : 1)
  }
}

// Local navigation is the default. Touch input requires explicit control in this live session.
@MainActor
private final class Trackpad {
  weak var canvas: DesktopScroll?
}

struct RemoteCanvas: View {
  let frame: UIImage
  var zoomTick = 0
  var screen = 0
  var onDetail: ((Bool) -> Void)? = nil
  var onTouch: ((TouchAction) -> Void)? = nil
  var framing: PrivateFraming? = nil
  var framingKey: PrivateFraming.Key? = nil
  /// Live pointer movement. Nil spot means drop any waiting move.
  var onMove: ((TouchPoint?) -> Void)? = nil
  @State private var trackpad = Trackpad()

  var body: some View {
    VStack(spacing: 0) {
      if let onTouch {
        TrackpadBar(trackpad: trackpad, send: onTouch).id(screen)
      }
      DesktopSurface(frame: frame, zoomTick: zoomTick, screen: screen, onDetail: onDetail,
        controlled: onTouch != nil, trackpad: trackpad, framing: framing, framingKey: framingKey,
        onMove: onTouch == nil ? nil : onMove)
        .accessibilityLabel("Shared computer screen")
    }
  }
}

private struct TrackpadBar: View {
  let trackpad: Trackpad
  let send: (TouchAction) -> Void
  @State private var dragOrigin: TouchPoint?

  var body: some View {
    HStack(spacing: 8) {
      Button {
        guard let point = trackpad.canvas?.target else { return }
        if let dragOrigin {
          send(.drag(dragOrigin, point))
          self.dragOrigin = nil
        } else {
          send(.tap(point))
        }
      } label: {
        Label(dragOrigin == nil ? "Click" : "Drop", systemImage: "cursorarrow.click")
          .frame(maxWidth: .infinity, minHeight: 44)
          .background(ocean, in: Capsule()).foregroundStyle(ink)
      }
      Button(dragOrigin == nil ? "Drag" : "Cancel") {
        dragOrigin = dragOrigin == nil ? trackpad.canvas?.target : nil
      }.frame(minWidth: 60, minHeight: 44)
      ForEach([3, -3], id: \.self) { lines in
        Button {
          if let point = trackpad.canvas?.target { send(.scroll(point, lines)) }
        } label: {
          Image(systemName: lines > 0 ? "arrow.up" : "arrow.down")
            .frame(width: 44, height: 44).background(panel, in: Circle())
        }
        .accessibilityLabel(lines > 0 ? "Scroll up" : "Scroll down")
        .disabled(dragOrigin != nil)
      }
    }
    .font(.subheadline.weight(.semibold)).foregroundStyle(.white)
    .padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: 350)
  }
}

private struct DesktopSurface: UIViewRepresentable {
  let frame: UIImage
  /// Changing this toggles between fit and a closer look, for a zoom button.
  var zoomTick = 0
  /// The selected display. Switching displays returns to the fit view.
  var screen = 0
  var onDetail: ((Bool) -> Void)? = nil
  let controlled: Bool
  let trackpad: Trackpad
  var framing: PrivateFraming? = nil
  var framingKey: PrivateFraming.Key? = nil
  var onMove: ((TouchPoint?) -> Void)? = nil
  func makeUIView(context: Context) -> DesktopScroll {
    let view = DesktopScroll()
    view.zoomTick = zoomTick
    view.screen = screen
    view.onDetail = onDetail
    trackpad.canvas = view
    view.setControl(controlled)
    view.onMove = onMove
    framing?.canvas = view
    view.framing = framing
    view.framingKey = framingKey
    return view
  }
  func updateUIView(_ view: DesktopScroll, context: Context) {
    view.onDetail = onDetail
    trackpad.canvas = view
    view.setControl(controlled)
    view.onMove = onMove
    if view.screen != screen {
      view.screen = screen
      view.refit()
    }
    view.display(frame)
    if view.zoomTick != zoomTick {
      view.zoomTick = zoomTick
      view.toggleZoom()
    }
  }
}
/// Watches fingers without ever recognizing, so pan, pinch and double tap behave as before.
private final class TouchWatcher: UIGestureRecognizer {
  /// A finger and the most that have been down at once, which stays high until all lift.
  var onTouch: ((UITouch?, Int) -> Void)?
  var onLift: (() -> Void)?
  private var down = Set<UITouch>()
  private var most = 0

  init() {
    super.init(target: nil, action: nil)
    cancelsTouchesInView = false
    delaysTouchesBegan = false
    delaysTouchesEnded = false
  }
  override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
  override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
    down.formUnion(touches)
    most = max(most, down.count)
    report()
  }
  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { report() }
  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift(touches) }
  override func reset() {
    down = []
    most = 0
  }
  private func report() { onTouch?(down.first, most) }
  private func lift(_ touches: Set<UITouch>) {
    down.subtract(touches)
    guard down.isEmpty else { return }
    onLift?()
    state = .failed
  }
}

/// A yellow ring edged in black, readable on light and dark screens.
private final class AimRingView: UIView {
  init() {
    super.init(frame: CGRect(x: 0, y: 0, width: AimRing.diameter, height: AimRing.diameter))
    isUserInteractionEnabled = false
    alpha = 0
    for (color, width) in [(UIColor.black, CGFloat(8)), (UIColor.systemYellow, CGFloat(4))] {
      let stroke = CAShapeLayer()
      stroke.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).cgPath
      stroke.fillColor = nil
      stroke.strokeColor = color.cgColor
      stroke.lineWidth = width
      layer.addSublayer(stroke)
    }
  }
  required init?(coder: NSCoder) { fatalError() }

  func show() {
    layer.removeAllAnimations()
    alpha = 1
  }
  func hide() {
    layer.removeAllAnimations()
    alpha = 0
  }
  func fadeAway() {
    guard alpha > 0 else { return }
    UIView.animate(withDuration: AimRing.fade, delay: AimRing.linger,
      options: .allowUserInteraction) { self.alpha = 0 }
  }
}

private final class PointerArrowView: UIView {
  init() {
    super.init(frame: PointerArrow.frame(tip: .zero))
    isUserInteractionEnabled = false
    // Position and mirroring both pivot on the tip.
    layer.anchorPoint = .zero
    let path = UIBezierPath()
    path.move(to: PointerArrow.points[0])
    PointerArrow.points.dropFirst().forEach { path.addLine(to: $0) }
    path.close()
    // The white fill goes over the stroke, leaving a black edge outside it.
    let edge = CAShapeLayer()
    edge.path = path.cgPath
    edge.strokeColor = UIColor.black.cgColor
    edge.lineWidth = PointerArrow.outline * 2
    edge.lineJoin = .round
    let fill = CAShapeLayer()
    fill.path = path.cgPath
    fill.fillColor = UIColor.white.cgColor
    layer.addSublayer(edge)
    layer.addSublayer(fill)
  }
  required init?(coder: NSCoder) { fatalError() }
}

final class DesktopScroll: UIScrollView, UIScrollViewDelegate {
  let picture = UIImageView()
  var source = CGSize.zero
  var viewport = CGSize.zero
  var zoomTick = 0
  var onDetail: ((Bool) -> Void)?
  private var sentDetail: Bool?
  var onMove: ((TouchPoint?) -> Void)?
  var screen = 0
  weak var framing: PrivateFraming?
  var framingKey: PrivateFraming.Key?
  private var restoringFraming = false
  private var controlled = false
  private var cursor: CGPoint?
  private let arrow = PointerArrowView()
  private let ring = AimRingView()
  private let watcher = TouchWatcher()
  private var aimTouch: UITouch?
  private var aimTouches = 0
  /// Where the ring is, in image coordinates, so it follows the picture while it lingers.
  private var aimSpot: CGPoint?
  private lazy var zoomTap = UITapGestureRecognizer(target: self, action: #selector(fitOrFill(_:)))
  private lazy var move = UIPanGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
  private let gestures = CursorGestures()

  // A second finger must be able to begin local pinch/pan even mid-swipe.
  private final class CursorGestures: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
      otherGestureRecognizer is UIPinchGestureRecognizer || otherGestureRecognizer is UIPanGestureRecognizer
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    delegate = self
    contentInsetAdjustmentBehavior = .never
    showsHorizontalScrollIndicator = false
    showsVerticalScrollIndicator = false
    bouncesZoom = true
    maximumZoomScale = 6
    minimumZoomScale = 1
    picture.contentMode = .scaleAspectFit
    addSubview(picture)
    zoomTap.numberOfTapsRequired = 2
    addGestureRecognizer(zoomTap)
    move.maximumNumberOfTouches = 1
    move.delegate = gestures
    move.isEnabled = false
    addGestureRecognizer(move)
    arrow.isHidden = true
    addSubview(arrow)
    addSubview(ring)
    watcher.onTouch = { [weak self] touch, count in self?.aim(touch, count: count) }
    watcher.onLift = { [weak self] in
      self?.aimTouch = nil
      self?.ring.fadeAway()
    }
    addGestureRecognizer(watcher)
  }
  required init?(coder: NSCoder) { fatalError() }

  func setControl(_ enabled: Bool) {
    guard controlled != enabled else { return }
    controlled = enabled
    cursor = nil
    panGestureRecognizer.minimumNumberOfTouches = enabled ? 2 : 1
    move.isEnabled = enabled
    clearAim()
    updateCursor()
  }

  private func aim(_ touch: UITouch?, count: Int) {
    aimTouch = touch
    aimTouches = count
    if count > 1 { onMove?(nil) }
    followAim()
  }

  /// Runs again after a scroll or zoom, which move the content under a still finger.
  private func followAim() {
    if let touch = aimTouch {
      aimSpot = picture.image == nil ? nil : AimRing.spot(
        touch.location(in: picture), image: picture.bounds, touches: aimTouches, controlled: controlled)
      if aimSpot == nil { ring.hide() } else { ring.show() }
    }
    if let aimSpot { ring.center = picture.convert(aimSpot, to: self) }
  }

  private func clearAim() {
    aimTouch = nil
    aimSpot = nil
    ring.hide()
  }

  var target: TouchPoint? {
    guard controlled, !isZooming, !isDragging, !isDecelerating, !arrow.isHidden,
      let cursor, picture.image != nil, bounds.contains(picture.convert(cursor, to: self))
    else { return nil }
    return TouchPoint(cursor, within: picture.bounds)
  }

  @objc private func moveCursor(_ gesture: UIPanGestureRecognizer) {
    let delta = gesture.translation(in: picture)
    gesture.setTranslation(.zero, in: picture)
    if gesture.state == .cancelled || gesture.state == .failed { onMove?(nil) }
    guard controlled, gesture.numberOfTouches == 1, !isZooming, !isDragging,
      gesture.state == .began || gesture.state == .changed else { return }
    updateCursor(delta)
    // Only a finger moving the arrow reaches the Mac. Layout, zoom and two-finger pans never do.
    if aimTouches <= 1, let target { onMove?(target) }
  }

  private func updateCursor(_ delta: CGPoint = .zero) {
    guard !restoringFraming else { return }
    guard controlled, picture.image != nil,
      let next = TrackpadPosition.moved(cursor, by: delta, viewport: convert(bounds, to: picture),
        image: picture.bounds) else {
      arrow.isHidden = true
      return
    }
    cursor = next
    let tip = picture.convert(next, to: self)
    let mirror = PointerArrow.mirror(tip: tip, in: bounds)
    arrow.center = tip
    arrow.transform = CGAffineTransform(scaleX: mirror.x, y: mirror.y)
    arrow.isHidden = false
  }

  func display(_ image: UIImage) {
    picture.image = image
    let aspect = image.size.width / image.size.height
    // Resolution changes on the same display must not reset the viewer's zoom.
    if source == .zero || abs(source.width / source.height - aspect) > 0.005 * aspect {
      source = image.size
      viewport = .zero
      setNeedsLayout()
    }
  }
  /// The next frame starts at the fit view, even when it has the same aspect ratio.
  func refit() { source = .zero; cursor = nil; clearAim(); onMove?(nil) }
  override func layoutSubviews() {
    super.layoutSubviews()
    guard source.width > 0, source.height > 0, bounds.width > 0, bounds.height > 0,
      viewport != bounds.size
    else { return }
    let previous = framingKey.flatMap { framing?.positions[$0] }
    let oldBounds = picture.bounds
    clearAim()
    onMove?(nil)
    restoringFraming = true
    viewport = bounds.size
    setZoomScale(1, animated: false)
    let ratio = min(bounds.width / source.width, bounds.height / source.height)
    picture.frame = CGRect(
      origin: .zero, size: CGSize(width: source.width * ratio, height: source.height * ratio))
    contentSize = picture.frame.size
    centerImage()
    contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
    if let previous {
      setZoomScale(previous.zoom, animated: false)
      let center = picture.convert(
        CGPoint(x: previous.center.x * picture.bounds.width, y: previous.center.y * picture.bounds.height),
        to: self)
      contentOffset = CGPoint(
        x: min(max(center.x - bounds.width / 2, -contentInset.left), contentSize.width - bounds.width + contentInset.right),
        y: min(max(center.y - bounds.height / 2, -contentInset.top), contentSize.height - bounds.height + contentInset.bottom))
    }
    cursor = TrackpadPosition.resized(cursor, from: oldBounds, to: picture.bounds)
    restoringFraming = false
    updateCursor()
    reportDetail()
  }
  func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
  func scrollViewDidZoom(_ scrollView: UIScrollView) {
    centerImage()
    updateCursor()
    followAim()
    rememberFraming()
    if !restoringFraming { reportDetail() }
  }
  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    updateCursor()
    followAim()
    rememberFraming()
  }

  private func rememberFraming() {
    guard let framingKey, !restoringFraming, picture.bounds.width > 0, picture.bounds.height > 0 else { return }
    let center = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: picture)
    framing?.positions[framingKey] = .init(
      zoom: zoomScale,
      center: CGPoint(x: center.x / picture.bounds.width, y: center.y / picture.bounds.height))
  }

  private func reportDetail() {
    guard let onDetail, viewport != .zero else { return }
    let pixels = max(picture.frame.width, picture.frame.height) * traitCollection.displayScale
    // A small gap keeps an animated pinch near the boundary from switching repeatedly.
    // Only a zoomed-in view asks for detail, so a fitted landscape view stays standard.
    let detail = zoomScale > 1.01 && pixels > (sentDetail == true ? 1280 : 1440)
    guard detail != sentDetail else { return }
    sentDetail = detail
    onDetail(detail)
  }
  func centerImage() {
    let x = max(0, (bounds.width - picture.frame.width) / 2)
    let y = max(0, (bounds.height - picture.frame.height) / 2)
    contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
  }
  func toggleZoom() {
    if zoomScale > 1.01 {
      setZoomScale(1, animated: true)
      return
    }
    let w = bounds.width / 2.5
    let h = bounds.height / 2.5
    let center = CGPoint(x: picture.bounds.midX, y: picture.bounds.midY)
    let c = controlled ? (cursor ?? center) : center
    zoom(to: CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h), animated: true)
  }
  @objc func fitOrFill(_ tap: UITapGestureRecognizer) {
    if zoomScale > 1.01 {
      setZoomScale(1, animated: true)
      return
    }
    let p = tap.location(in: picture)
    let fill = max(bounds.width / picture.bounds.width, bounds.height / picture.bounds.height)
    let scale = min(maximumZoomScale, fill < 1.05 ? 2 : fill)
    let w = bounds.width / scale
    let h = bounds.height / scale
    zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
  }
}
