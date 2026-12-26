// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CryptoKit
import ImageIO
import LocalAuthentication
import Network
import SwiftUI
import VisionKit

struct Peer: Codable, Identifiable, Equatable {
  var name: String, ip: String, os: String, pin: Data, secret: String
  var id: Data { pin }
  init?(_ invitation: String) {
    let a = invitation.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ":")
    func decode(_ s: String) -> Data? {
      Data(
        base64Encoded: s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(
          of: "_", with: "/") + String(repeating: "=", count: (4 - s.count % 4) % 4))
    }
    guard a.count == 6, a[0] == "R1", IPv4Address(a[1]) != nil,
      ["darwin", "windows"].contains(a[2]),
      let label = decode(a[3]), let name = String(data: label, encoding: .utf8), !name.isEmpty,
      let p = decode(a[4]), p.count == 32, decode(a[5])?.count == 32, a[5].count == 43
    else { return nil }
    self.name = name
    ip = a[1]
    os = a[2]
    pin = p
    secret = a[5]
  }
}
enum Vault {
  private static func query(_ account: String) -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: "local.pocketdive.peers",
      kSecAttrAccount as String: account,
    ]
  }

  static func read() throws -> [Peer] {
    guard let data = try readData("devices") else { return [] }
    return try JSONDecoder().decode([Peer].self, from: data)
  }

  static func save(_ list: [Peer]) throws {
    try saveData(JSONEncoder().encode(list), account: "devices")
  }

  static func recovery() -> MenuInvite? {
    guard let data = try? readData("menu-recovery"), let link = String(data: data, encoding: .utf8)
    else { return nil }
    return MenuInvite(link)
  }

  static func saveRecovery(_ invite: MenuInvite) throws {
    try saveData(Data(invite.link.utf8), account: "menu-recovery")
  }

  static func clearRecovery() {
    SecItemDelete(query("menu-recovery") as CFDictionary)
  }

  // MARK: Trusted Mac (one tap, Face ID)

  /// The trusted Mac's invite link: its long-lived key T in the pocket mailbox format. Never log it.
  enum TrustRead {
    case found(MenuInvite)
    case missing
    case cancelled
    case failed
  }

  /// True when a trusted Mac is saved. Asks for attributes only, never the secret, so there is
  /// no Face ID prompt (and a locked item still counts as present).
  static func hasTrusted() -> Bool {
    recoverTrusted()
    let context = LAContext()
    context.interactionNotAllowed = true
    var q = query(MenuTrust.trustedAccount)
    q[kSecReturnAttributes as String] = true
    q[kSecUseAuthenticationContext as String] = context
    let status = SecItemCopyMatching(q as CFDictionary, nil)
    return status == errSecSuccess || status == errSecInteractionNotAllowed
  }

  /// Reads the trusted invite behind Face ID or the passcode. Blocks while the system prompt is up.
  /// Pass `context` to keep the authenticated session for a later saveTrusted (Replace).
  static func readTrusted(reason: String = MenuTrust.startReason, context: LAContext = LAContext()) -> TrustRead {
    recoverTrusted()
    context.localizedReason = reason
    var q = query(MenuTrust.trustedAccount)
    q[kSecReturnData as String] = true
    q[kSecUseAuthenticationContext as String] = context
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    switch status {
    case errSecSuccess:
      guard let data = result as? Data, let link = String(data: data, encoding: .utf8),
        let invite = MenuInvite(link)
      else { return .failed }
      return .found(invite)
    case errSecItemNotFound: return .missing
    case errSecUserCanceled, errSecAuthFailed: return .cancelled
    default: return .failed
    }
  }

  /// The saved trusted Mac's mailbox id (sha256 of T, not the key), from the item's label.
  /// Attributes only, so no Face ID prompt.
  static func trustedID() -> String? {
    recoverTrusted()
    let context = LAContext()
    context.interactionNotAllowed = true
    var q = query(MenuTrust.trustedAccount)
    q[kSecReturnAttributes as String] = true
    q[kSecUseAuthenticationContext as String] = context
    var result: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
      let attributes = result as? [String: Any], let label = attributes[kSecAttrLabel as String] as? String,
      label.hasPrefix("trusted:")
    else { return nil }
    return String(label.dropFirst(8))
  }

  /// Serializes a swap against the recovery check, so a read never "recovers" a half-done swap.
  private static let trustLock = NSLock()

  /// Puts a stranded backup key (app killed mid-swap) back in the trusted slot. See MenuTrust.recoverTrusted.
  private static func recoverTrusted() {
    trustLock.lock()
    defer { trustLock.unlock() }
    MenuTrust.recoverTrusted(in: KeychainTrustedItems())
  }

  /// Saves the trusted invite behind Face ID or the passcode. Only a phone with no passcode set
  /// may fall back to a plain this-device-only item; any other failure throws and saves nothing.
  /// MenuTrust.swapTrusted moves the old item to a backup account, adds the new one, and puts the
  /// old one back if that fails, so a failed save never loses the old key.
  /// The backup rename touches a Face ID protected item, so Replace passes the LAContext that
  /// readTrusted already authenticated. Without it the rename may prompt again (on the main
  /// actor) or fail; a failed rename throws before anything changes and the old key stays.
  static func saveTrusted(_ invite: MenuInvite, context: LAContext? = nil) throws {
    trustLock.lock()
    defer { trustLock.unlock() }
    try MenuTrust.swapTrusted(link: invite.link, id: invite.id, in: KeychainTrustedItems(context: context))
  }

  /// The real Keychain behind MenuTrust.swapTrusted.
  private final class KeychainTrustedItems: TrustedItems {
    private let authentication: LAContext?
    init(context: LAContext? = nil) { authentication = context }

    func exists(_ account: String) -> Bool {
      let context = LAContext()
      context.interactionNotAllowed = true
      var q = Vault.query(account)
      q[kSecReturnAttributes as String] = true
      q[kSecUseAuthenticationContext as String] = context
      let status = SecItemCopyMatching(q as CFDictionary, nil)
      return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    func add(_ account: String, link: String, id: String) throws {
      try Vault.addTrusted(Data(link.utf8), id: id, account: account)
    }

    func delete(_ account: String) {
      SecItemDelete(Vault.query(account) as CFDictionary)
    }

    func rename(_ from: String, to: String) throws {
      var q = Vault.query(from)
      if let authentication { q[kSecUseAuthenticationContext as String] = authentication }
      guard
        SecItemUpdate(q as CFDictionary, [kSecAttrAccount as String: to] as CFDictionary)
          == errSecSuccess
      else { throw CocoaError(.fileWriteNoPermission) }
    }
  }

  private static func addTrusted(_ data: Data, id: String, account: String) throws {
    var values: [String: Any] = [kSecValueData as String: data, kSecAttrLabel as String: "trusted:" + id]
    guard
      let access = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
    else { throw CocoaError(.fileWriteNoPermission) }
    values[kSecAttrAccessControl as String] = access
    var status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil)
    if status != errSecSuccess {
      var error: NSError?
      _ = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
      guard MenuTrust.mayStoreUnprotected(errorDomain: error?.domain, errorCode: error?.code) else {
        throw CocoaError(.fileWriteNoPermission)
      }
      values[kSecAttrAccessControl as String] = nil
      values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
      status = SecItemAdd(query(account).merging(values) { $1 } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
  }

  /// Deletes the trusted item and any staging or backup copy of it.
  static func clearTrusted() {
    MenuTrust.clearTrusted(in: KeychainTrustedItems())
    // The Mac's name, last connection and route go with it.
    MenuTrustedName.clear()
  }

  private static func readData(_ account: String) throws -> Data? {
    var q = query(account)
    q[kSecReturnData as String] = true
    var result: CFTypeRef?
    let status = SecItemCopyMatching(q as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data else {
      throw CocoaError(.fileReadNoPermission)
    }
    return data
  }

  private static func saveData(_ data: Data, account: String) throws {
    let q = query(account)
    let values: [String: Any] = [
      kSecValueData as String: data,
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
    ]
    var status = SecItemUpdate(q as CFDictionary, values as CFDictionary)
    if status == errSecItemNotFound {
      status = SecItemAdd(q.merging(values) { $1 } as CFDictionary, nil)
    }
    guard status == errSecSuccess else { throw CocoaError(.fileWriteNoPermission) }
  }
}
final class Pin: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  let expected: Data
  init(_ data: Data) { expected = data }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
      let trust = challenge.protectionSpace.serverTrust,
      let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
      Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == expected
    else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      return
    }
    completionHandler(.useCredential, URLCredential(trust: trust))
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
final class Voice {
  let engine = AVAudioEngine()
  let limit = DispatchSemaphore(value: 4)
  private var installedTap = false
  // Delivers 24 kHz mono 16-bit PCM. With `frameBytes` the stream is cut into
  // fixed packets, as the menu helper requires 960-byte (20 ms) frames.
  func start(frameBytes: Int? = nil, preferredInput: AVAudioSessionPortDescription? = nil, _ sink: @escaping (Data, @escaping () -> Void) -> Void) throws {
    let a = AVAudioSession.sharedInstance()
    // The iOS 18 SDK calls the same hands-free microphone option allowBluetooth.
    #if compiler(>=6.2)
      try a.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
    #else
      try a.setCategory(.record, mode: .default, options: [.allowBluetooth])
    #endif
    try a.setActive(true)
    if let preferredInput {
      try a.setPreferredInput(preferredInput)
      guard a.currentRoute.inputs.first?.uid == preferredInput.uid else {
        throw CocoaError(.featureUnsupported)
      }
    }
    let source = engine.inputNode
    let f = source.outputFormat(forBus: 0)
    guard f.sampleRate > 0, f.channelCount > 0,
      let dest = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: false),
      let converter = AVAudioConverter(from: f, to: dest)
    else { throw CocoaError(.featureUnsupported) }
    let gate = limit
    var pending = Data()
    source.installTap(onBus: 0, bufferSize: 960, format: f) { buf, _ in
      guard let out = AVAudioPCMBuffer(pcmFormat: dest, frameCapacity: 4096) else { return }
      var supplied = false
      let status = converter.convert(to: out, error: nil) { _, state in
        if supplied {
          state.pointee = .noDataNow
          return nil
        }
        supplied = true
        state.pointee = .haveData
        return buf
      }
      guard status != .error, out.frameLength > 0, let p = out.int16ChannelData else { return }
      let pcm = Data(bytes: p[0], count: Int(out.frameLength) * 2)
      guard let size = frameBytes else {
        guard gate.wait(timeout: .now()) == .success else { return }
        sink(pcm) { gate.signal() }
        return
      }
      pending.append(pcm)
      // Keep at most a quarter second if the receiver falls behind.
      if pending.count > size * 12 { pending.removeFirst(pending.count - size * 12) }
      while pending.count >= size {
        let frame = Data(pending.prefix(size))
        pending.removeFirst(size)
        guard gate.wait(timeout: .now()) == .success else { continue }
        sink(frame) { gate.signal() }
      }
    }
    installedTap = true
    try engine.start()
  }
  func stop() {
    engine.stop()
    if installedTap {
      engine.inputNode.removeTap(onBus: 0)
      installedTap = false
    }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
enum PrivateDisplay: String, Identifiable, CaseIterable {
  case main, second, both

  var id: Self { self }
  var label: String { rawValue.capitalized }
  var request: String { self == .both ? "pair" : rawValue }

  func received(available: Int) -> Self { available == 2 ? self : .main }
}

struct PrivateFrameGate {
  struct Request {
    let display: PrivateDisplay
    fileprivate let revision: Int
  }

  private var revision = 0

  func request(for display: PrivateDisplay) -> Request {
    Request(display: display, revision: revision)
  }

  mutating func invalidate() {
    revision += 1
  }

  func accepts(_ request: Request) -> Bool {
    request.revision == revision
  }

  func losesSecond(_ request: Request) -> Bool {
    accepts(request) && request.display != .main
  }
}

// All geometry is in unscaled picture coordinates. No gesture emits a host event.
enum TrackpadPosition {
  static func resized(_ point: CGPoint?, from old: CGRect, to new: CGRect) -> CGPoint? {
    guard let point, !old.isEmpty, !new.isEmpty else { return nil }
    return CGPoint(x: new.minX + (point.x - old.minX) * new.width / old.width,
      y: new.minY + (point.y - old.minY) * new.height / old.height)
  }

  static func moved(_ current: CGPoint?, by delta: CGPoint, viewport: CGRect, image: CGRect) -> CGPoint? {
    let visible = viewport.intersection(image)
    guard !visible.isEmpty, delta.x.isFinite, delta.y.isFinite else { return nil }
    let p = current ?? CGPoint(x: visible.midX, y: visible.midY)
    return CGPoint(x: min(visible.maxX.nextDown, max(visible.minX, p.x + delta.x)),
      y: min(visible.maxY.nextDown, max(visible.minY, p.y + delta.y)))
  }
}

struct SessionMicStart {
  private var pending = false
  mutating func arm(_ enabled: Bool) { pending = enabled }
  mutating func take() -> Bool {
    defer { pending = false }
    return pending
  }
  mutating func cancel() { pending = false }
}

enum TouchControlMode: Equatable {
  case viewOnly, requesting, granted
  var isGranted: Bool { self == .granted }
  var title: String {
    switch self {
    case .viewOnly: return "Control"
    case .requesting: return "Cancel request"
    case .granted: return "Stop control"
    }
  }
}

struct PrivateTouchGrant {
  enum Reply { case ignored, release, denied }

  private var display: PrivateDisplay?
  private var awaitingRelease = false
  private(set) var mode = TouchControlMode.viewOnly

  mutating func request(display: PrivateDisplay, ready: Bool) -> Bool {
    guard ready, display != .both, !awaitingRelease, mode == .viewOnly else { return false }
    self.display = display
    mode = .requesting
    return true
  }

  mutating func receive(_ message: String, ready: Bool, visible: PrivateDisplay?) -> Reply {
    guard ready else { return .ignored }
    switch message {
    case "PH1:control:on":
      guard mode == .requesting, let display, display == visible else {
        mode = .viewOnly
        display = nil
        guard !awaitingRelease else { return .ignored }
        awaitingRelease = true
        return .release
      }
      mode = .granted
      return .ignored
    case "PH1:control:off":
      let declined = mode == .requesting
      mode = .viewOnly
      display = nil
      awaitingRelease = false
      return declined ? .denied : .ignored
    default: return .ignored
    }
  }

  mutating func stop() -> Bool {
    guard mode != .viewOnly else { return false }
    mode = .viewOnly
    display = nil
    awaitingRelease = true
    return true
  }

  func index(for visible: PrivateDisplay?) -> Int? {
    guard mode == .granted, let display, display == visible else { return nil }
    switch display {
    case .main: return 0
    case .second: return 1
    case .both: return nil
    }
  }
}

enum PrivateCrop {
  static func lensSize(for pixels: CGSize) -> CGSize {
    let scale = min(1, 600 / max(pixels.width, pixels.height))
    return CGSize(width: max(1, floor(pixels.width * scale)),
                  height: max(1, floor(pixels.height * scale)))
  }

  static func pixels(visible: CGRect, imageBounds: CGRect, imagePixels: CGSize) -> CGRect? {
    let rect = visible.intersection(imageBounds)
    guard !rect.isEmpty, imageBounds.width > 0, imageBounds.height > 0,
      imagePixels.width > 0, imagePixels.height > 0
    else { return nil }
    return CGRect(
      x: (rect.minX - imageBounds.minX) / imageBounds.width * imagePixels.width,
      y: (rect.minY - imageBounds.minY) / imageBounds.height * imagePixels.height,
      width: rect.width / imageBounds.width * imagePixels.width,
      height: rect.height / imageBounds.height * imagePixels.height
    ).integral.intersection(CGRect(origin: .zero, size: imagePixels))
  }
}

struct PrivateDisplayRequests {
  enum Kind: String, CaseIterable {
    case second, virtual

    var label: String { self == .second ? "Ask for second display" : "Ask for virtual display" }
    var name: String { self == .second ? "Second display" : "Virtual display" }
  }

  private(set) var ready = false
  private(set) var pending: Kind?
  private(set) var notice = ""
  private(set) var targetRevision = 0
  private var lastApproved: Kind?

  mutating func request(_ kind: Kind) -> Bool {
    guard ready, pending == nil else { return false }
    pending = kind
    notice = "Waiting for approval on the Mac"
    return true
  }

  func targetChanged(for display: PrivateDisplay, since revision: Int) -> Bool {
    display != .main && targetRevision != revision
  }

  mutating func accept(_ message: String) -> Bool {
    if message == "PH1:ready" {
      ready = true
      return true
    }
    guard ready else { return false }
    for kind in Kind.allCases {
      let prefix = "PH1:" + kind.rawValue + ":"
      guard message.hasPrefix(prefix) else { continue }
      switch message.dropFirst(prefix.count) {
      case "on":
        lastApproved = kind
        targetRevision += 1
        notice = kind.name + " approved"
      case "off":
        // A rate-limited repeat and a revoked grant carry the same message.
        // Invalidate the image each time this target could have been revoked.
        if lastApproved == kind { targetRevision += 1 }
        notice = kind.name + " unavailable or declined"
      default: return false
      }
      if pending == kind { pending = nil }
      return true
    }
    return false
  }
}

struct PrivateMicPermission {
  enum Scene { case inactive, active, background }
  enum Result { case ignored, denied, granted }

  private var scene = Scene.inactive
  private var pending: (token: UUID, bluetoothOnly: Bool)?
  private var granted = false

  mutating func move(to scene: Scene) {
    self.scene = scene
    if scene == .background { cancel() }
  }

  mutating func request(bluetoothOnly: Bool) -> UUID? {
    guard scene == .active, pending == nil else { return nil }
    let token = UUID()
    pending = (token, bluetoothOnly)
    return token
  }

  mutating func resolve(_ token: UUID, allowed: Bool) -> Result {
    guard pending?.token == token else { return .ignored }
    guard allowed else {
      cancel()
      return .denied
    }
    granted = true
    return .granted
  }

  mutating func takeApprovedInput() -> Bool? {
    guard scene == .active, granted, let pending else { return nil }
    cancel()
    return pending.bluetoothOnly
  }

  mutating func cancel() {
    pending = nil
    granted = false
  }
}

// Serialize audio submission and turn changes. A retiring tap cannot put PCM after mute.
private final class PrivateAudioTurn: @unchecked Sendable {
  private let lock = NSLock()
  private var route: String?

  func begin(route: String) {
    lock.lock()
    self.route = route
    lock.unlock()
  }

  func submit(_ socket: URLSessionWebSocketTask, _ data: Data, done: @escaping () -> Void) {
    lock.lock()
    defer { lock.unlock() }
    guard let route, AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid == route else {
      done()
      return
    }
    socket.send(.data(data)) { _ in done() }
  }

  func stop() {
    lock.lock()
    route = nil
    lock.unlock()
  }
}

@MainActor final class Link: ObservableObject {
  @Published private(set) var list: [Peer] = []
  @Published private(set) var selected: Peer?
  /// Names one connect() until close(). Automatic retries keep it, so an old action can't reach a new session.
  @Published private(set) var sessionID: UUID?
  @Published private(set) var image: UIImage?
  @Published private(set) var display = PrivateDisplay.main
  @Published private(set) var displayCount = 1
  @Published private(set) var status = ""
  @Published private(set) var speaking = false
  @Published private(set) var inputRoute = ""
  @Published private var touchGrant = PrivateTouchGrant()
  @Published private(set) var displayRequests = PrivateDisplayRequests()
  @Published var alert = ""
  var touchControl: TouchControlMode { touchGrant.mode }
  var touchControlAvailable: Bool {
    displayRequests.ready && image != nil && display != .both
  }
  var metaActive = false
  var onConnectionLoss: (() -> Void)?
  var onDisplayInvalidated: (() -> Void)?
  private var frameGate = PrivateFrameGate()
  private var task: URLSessionWebSocketTask?
  private var session: URLSession?
  private var voice: Voice?
  private var turn: PrivateAudioTurn?
  private var inputUID: String?
  private var micPermission = PrivateMicPermission()
  private var timeout: Task<Void, Never>?
  private var retry: Task<Void, Never>?
  private var retries = 0
  private var shownFrame = false
  private var detailRequested = false
  private var detailAllowed = true
  private var requestedDetail = false
  private var preferredDisplays: [Data: PrivateDisplay] = [:]

  init() {
    do { list = try Vault.read() } catch { alert = "Unlock the phone to read paired computers." }
  }
  func save(_ peers: [Peer]) {
    do {
      try Vault.save(peers)
      list = peers
      preferredDisplays = preferredDisplays.filter { id, _ in peers.contains { $0.id == id } }
    } catch { alert = "Could not save to Keychain." }
  }
  func add(_ text: String) {
    guard let p = Peer(text) else {
      alert = "Invalid invitation. Scan the host QR or paste the entire R1 code."
      return
    }
    save(list.filter { $0.id != p.id } + [p])
  }
  private var micOnFirstFrame = SessionMicStart()

  func connect(_ p: Peer, startWithMic: Bool = false) {
    close()
    micOnFirstFrame.arm(startWithMic)
    sessionID = UUID()
    selected = p
    status = "Connecting"
    open(p)
  }
  func selectDisplay(_ next: PrivateDisplay) {
    guard displayCount == 2, display != next else { return }
    stopTouchControl()
    if let selected { preferredDisplays[selected.id] = next }
    display = next
    detailRequested = false
    invalidateImage()
  }
  func setDetail(_ detail: Bool) {
    detailRequested = detail
  }
  private func open(_ p: Peer) {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.urlCredentialStorage = nil
    let s = URLSession(configuration: config, delegate: Pin(p.pin), delegateQueue: nil)
    session = s
    var req = URLRequest(url: URL(string: "wss://" + p.ip + ":49721/session")!)
    req.setValue("Bearer " + p.secret, forHTTPHeaderField: "Authorization")
    let t = s.webSocketTask(with: req)
    t.maximumMessageSize = 8 * 1024 * 1024
    task = t
    t.resume()
    Task {
      guard task === t else { return }
      var metadata: Int?
      var frameRequest = requestFrame(t)
      do {
        while task === t {
          let packet = try await t.receive()
          guard task === t else { return }
          switch packet {
          case .data(let data):
            guard frameGate.accepts(frameRequest) else {
              metadata = nil
              frameRequest = requestFrame(t)
              continue
            }
            guard let img = Self.decodeJPEG(data) else {
              end("Invalid desktop image.")
              return
            }
            let available = metadata ?? 1
            let oldCount = displayCount
            displayCount = available
            let receivedDisplay = frameRequest.display.received(available: available)
            if available == 1 && display != .main {
              selectFallbackDisplay()
            } else if oldCount == 1, available == 2,
              let remembered = preferredDisplays[p.id], remembered != display
            {
              selectDisplay(remembered)
            }
            if receivedDisplay == display {
              image = img
              if micOnFirstFrame.take() {
                requestMicrophone(bluetoothOnly: metaActive)
              }
            }
            metadata = nil
            shownFrame = true
            retries = 0
            status = ""
            frameRequest = requestFrame(t)
          case .string(let message):
            switch message {
            case "XR1:1":
              metadata = 1
              if frameGate.losesSecond(frameRequest) {
                image = nil
                onDisplayInvalidated?()
              }
            case "XR1:2": metadata = 2
            case "PH1:control:on", "PH1:control:off":
              let response = touchGrant.receive(message, ready: displayRequests.ready, visible: image == nil ? nil : display)
              switch response {
              case .release: send("pairhop", fields: ["text": "release control"])
              case .denied: alert = "Touch control was declined or unavailable."
              case .ignored: break
              }
            default:
              let revision = displayRequests.targetRevision
              if displayRequests.accept(message) {
                if displayRequests.targetChanged(for: display, since: revision) {
                  stopTouchControl()
                  invalidateImage()
                }
                continue
              }
              if message.hasPrefix("Audio") {
                mute()
                alert = message
              } else if message.hasPrefix("Screen"), requestedDetail {
                lost("Detail unavailable.")
                return
              } else if message.hasPrefix("Screen") {
                end("Display unavailable. Check screen recording access on the computer.")
                return
              }
            }
          @unknown default: break
          }
        }
      } catch {
        guard task === t else { return }
        let code = (t.response as? HTTPURLResponse)?.statusCode
        let tlsError = (error as? URLError).map {
          [.secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
           .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .cancelled].contains($0.code)
        } ?? false
        if code == 401 || code == 403 {
          end("Invitation rejected. Pair this computer again.")
        } else if code == 409 && !shownFrame {
          // The previous socket can still be closing on a quick restart.
          if retries == 0 { lost("Waiting for the last session to close.") }
          else { end("The computer already has a session. Close it and try again.") }
        } else if tlsError {
          end("Secure connection failed. Pair again if the computer’s certificate changed.")
        } else if t.closeCode == .normalClosure || t.closeCode == .policyViolation {
          end("The computer ended the session.")
        } else {
          lost("Connection lost.")
        }
      }
    }
  }
  private func selectFallbackDisplay() {
    stopTouchControl()
    display = .main
    detailRequested = false
    invalidateImage()
  }
  private func invalidateImage() {
    frameGate.invalidate()
    image = nil
    onDisplayInvalidated?()
  }
  private static func decodeJPEG(_ data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) == "public.jpeg" as CFString,
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let w = properties[kCGImagePropertyPixelWidth] as? Int,
      let h = properties[kCGImagePropertyPixelHeight] as? Int,
      w > 0, h > 0, w <= 12_000_000 / h
    else { return nil }
    return UIImage(data: data)
  }
  private func requestFrame(_ socket: URLSessionWebSocketTask) -> PrivateFrameGate.Request {
    let request = frameGate.request(for: display)
    let detail = detailAllowed && detailRequested
    requestedDetail = detail
    send("frame", displayExtension: true, fields: ["text": request.display.request + (detail ? "-detail" : ""),
                           "xr": metaActive ? "meta" : "ios"])
    timeout?.cancel()
    timeout = Task {
      do { try await Task.sleep(for: .seconds(detail ? 23 : 10)) } catch { return }
      guard task === socket else { return }
      lost("No display received.")
    }
    return request
  }
  func toggleTouchControl() {
    guard touchControlAvailable, displayRequests.pending == nil else { return }
    if touchControl == .viewOnly {
      guard touchGrant.request(display: display, ready: displayRequests.ready) else { return }
      send("pairhop", fields: ["text": "request control"])
    } else {
      stopTouchControl()
    }
  }
  func sendTouch(_ action: TouchAction) {
    guard displayRequests.ready, let index = touchGrant.index(for: image == nil ? nil : display) else { return }
    send("pairhop", fields: ["text": action.command(display: index)])
  }
  func stopTouchControl() {
    guard touchGrant.stop() else { return }
    send("pairhop", fields: ["text": "release control"])
  }
  func requestDisplay(_ kind: PrivateDisplayRequests.Kind) {
    guard task != nil, touchControl == .viewOnly, displayRequests.request(kind) else { return }
    send("pairhop", fields: ["text": "request " + kind.rawValue])
  }
  private func send(_ op: String, displayExtension: Bool = false, fields: [String: String] = [:]) {
    guard let t = task else { return }
    var object: [String: Any] = fields
    object["op"] = op
    if displayExtension { object["pairhop"] = 1 }
    guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
    t.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
  }
  private func lost(_ message: String) {
    if requestedDetail { detailAllowed = false }
    releaseSocket()
    onConnectionLoss?()
    let delays = detailAllowed ? [1.0, 2.5, 5.0] : [1.0, 5.0, 16.0]
    guard let selected, retries < delays.count else {
      end(message + " Check sharing and your network.")
      return
    }
    let delay = delays[retries]
    retries += 1
    status = "Reconnecting \(retries)/3"
    retry = Task {
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      open(selected)
    }
  }
  private func end(_ message: String) {
    close()
    alert = message
  }
  private func releaseSocket() {
    stopTouchControl()
    // Retrying a socket before the first frame keeps the original start choice.
    micPermission.cancel()
    stopMicrophone()
    timeout?.cancel()
    timeout = nil
    task?.cancel(with: .goingAway, reason: nil)
    task = nil
    session?.invalidateAndCancel()
    session = nil
    displayCount = 1
    displayRequests = PrivateDisplayRequests()
    touchGrant = PrivateTouchGrant()
    selectFallbackDisplay()
  }
  func close() {
    retry?.cancel()
    retry = nil
    if selected != nil { onConnectionLoss?() }
    micOnFirstFrame.cancel()
    releaseSocket()
    selected = nil
    sessionID = nil
    shownFrame = false
    retries = 0
    detailAllowed = true
    requestedDetail = false
    status = ""
  }
  func toggle(bluetoothOnly: Bool = false) {
    if speaking {
      mute()
      return
    }
    requestMicrophone(bluetoothOnly: bluetoothOnly || metaActive)
  }

  private func requestMicrophone(bluetoothOnly: Bool) {
    guard let t = task, image != nil, !speaking,
      let token = micPermission.request(bluetoothOnly: bluetoothOnly)
    else { return }
    Task {
      let allowed = await AVAudioApplication.requestRecordPermission()
      guard task === t else { return }
      switch micPermission.resolve(token, allowed: allowed) {
      case .ignored: break
      case .denied: alert = "Allow microphone access in iPhone Settings."
      case .granted: startApprovedMicrophone()
      }
    }
  }

  func micSceneChanged(_ scene: PrivateMicPermission.Scene) {
    if scene == .background { micOnFirstFrame.cancel() }
    micPermission.move(to: scene)
    if scene == .active {
      startApprovedMicrophone()
    } else {
      stopMicrophone()
    }
  }

  private func startApprovedMicrophone() {
    guard UIApplication.shared.applicationState == .active, let t = task,
      let requireBluetooth = micPermission.takeApprovedInput()
    else { return }
    let audio = AVAudioSession.sharedInstance()
    let v = Voice()
    let turn = PrivateAudioTurn()
    voice = v
    self.turn = turn
    do {
      // Discover HFP inputs only after enabling the record category. Never substitute the iPhone mic.
      let preferredInput = try requireBluetooth ? Self.currentBluetoothInput(audio) : nil
      // R1 accepts the whole converted buffer, up to 4096 samples (8192 bytes).
      try v.start(preferredInput: preferredInput) { data, done in
        turn.submit(t, data, done: done)
      }
      guard let input = audio.currentRoute.inputs.first,
        preferredInput == nil || input.uid == preferredInput?.uid
      else { throw CocoaError(.featureUnsupported) }
      inputUID = input.uid
      inputRoute = input.portName
      send("mic")
      turn.begin(route: input.uid)
      speaking = true
    } catch {
      mute()
      alert = requireBluetooth
        ? "Select the glasses as your Bluetooth input before turning the mic on."
        : "Microphone unavailable."
    }
  }
  private static func currentBluetoothInput(_ audio: AVAudioSession) throws -> AVAudioSessionPortDescription {
    #if compiler(>=6.2)
      try audio.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
    #else
      try audio.setCategory(.record, mode: .default, options: [.allowBluetooth])
    #endif
    try audio.setActive(true)
    guard let input = audio.currentRoute.inputs.first, input.portType == .bluetoothHFP else {
      throw CocoaError(.featureUnsupported)
    }
    return input
  }
  func routeChanged() {
    guard speaking, AVAudioSession.sharedInstance().currentRoute.inputs.first?.uid != inputUID else { return }
    mute()
    alert = "Microphone changed. Turn the mic back on to use the current input."
  }
  func mute() {
    micOnFirstFrame.cancel()
    micPermission.cancel()
    stopMicrophone()
  }

  private func stopMicrophone() {
    turn?.stop()
    turn = nil
    voice?.stop()
    voice = nil
    if speaking { send("mute") }
    speaking = false
    inputUID = nil
    inputRoute = ""
  }
}
struct Scan: UIViewControllerRepresentable {
  var found: (String) -> Void
  final class Handler: NSObject, DataScannerViewControllerDelegate {
    let done: (String) -> Void
    var consumed = false
    init(_ done: @escaping (String) -> Void) { self.done = done }
    func dataScanner(
      _ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
      allItems: [RecognizedItem]
    ) {
      for item in addedItems {
        if !consumed, case .barcode(let b) = item, let s = b.payloadStringValue, (s.hasPrefix("R1:") || MenuInvite(s) != nil)
        {
          consumed = true
          dataScanner.stopScanning()
          done(s)
        }
      }
    }
  }
  func makeCoordinator() -> Handler { Handler(found) }
  func makeUIViewController(context: Context) -> DataScannerViewController {
    let v = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
    v.delegate = context.coordinator
    Task { try? v.startScanning() }
    return v
  }
  func updateUIViewController(_ v: DataScannerViewController, context: Context) {}
}
