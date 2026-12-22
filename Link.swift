// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CryptoKit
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
  func start(_ socket: URLSessionWebSocketTask) throws {
    try start { data, done in socket.send(.data(data)) { _ in done() } }
  }
  // Delivers 24 kHz mono 16-bit PCM. With `frameBytes` the stream is cut into
  // fixed packets, as the menu helper requires 960-byte (20 ms) frames.
  func start(frameBytes: Int? = nil, _ sink: @escaping (Data, @escaping () -> Void) -> Void) throws {
    let a = AVAudioSession.sharedInstance()
    // The iOS 18 SDK calls the same hands-free microphone option allowBluetooth.
    #if compiler(>=6.2)
      try a.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
    #else
      try a.setCategory(.record, mode: .default, options: [.allowBluetooth])
    #endif
    try a.setActive(true)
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
    try engine.start()
  }
  func stop() {
    engine.stop()
    engine.inputNode.removeTap(onBus: 0)
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}
@MainActor final class Link: ObservableObject {
  @Published var list: [Peer] = []
  @Published var selected: Peer?
  @Published var image: UIImage?
  @Published var alert = ""
  @Published var speaking = false
  @Published private(set) var touchControlAvailable = false
  @Published private(set) var touchControl = TouchControlMode.viewOnly
  private var task: URLSessionWebSocketTask?
  private var session: URLSession?
  private var voice: Voice?
  private var timeout: Task<Void, Never>?
  private var last = Date()
  init() {
    do { list = try Vault.read() } catch { alert = "Unlock the phone to read paired computers." }
  }
  func save(_ peers: [Peer]) {
    do {
      try Vault.save(peers)
      list = peers
    } catch { alert = "Could not save to Keychain." }
  }
  func add(_ text: String) {
    guard let p = Peer(text) else {
      alert = "Invalid invitation. Scan the host QR or paste the entire R1 code."
      return
    }
    save(list.filter { $0.id != p.id } + [p])
  }
  func connect(_ p: Peer) {
    close()
    selected = p
    last = Date()
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 8
    config.urlCredentialStorage = nil
    let s = URLSession(configuration: config, delegate: Pin(p.pin), delegateQueue: nil)
    session = s
    var req = URLRequest(url: URL(string: "wss://" + p.ip + ":49721/session")!)
    req.setValue("Bearer " + p.secret, forHTTPHeaderField: "Authorization")
    let t = s.webSocketTask(with: req)
    task = t
    t.resume()
    send(.frame)
    timeout = Task {
      while task === t {
        try? await Task.sleep(for: .seconds(1))
        if task === t && Date().timeIntervalSince(last) > 10 {
          close()
          alert = "Connection timed out. Check your network and host."
        }
      }
    }
    Task {
      do {
        while task === t {
          let packet = try await t.receive()
          guard task === t else { return }
          switch packet {
          case .data(let data):
            guard let img = UIImage(data: data) else { throw URLError(.cannotDecodeContentData) }
            image = img
            last = Date()
            send(.frame)
          case .string(let message):
            if handleTouchStatus(message) { continue }
            if message.hasPrefix("Audio") { mute() }
            if message.hasPrefix("Screen") { close() }
            alert = message
          @unknown default: break
          }
        }
      } catch {
        if task === t {
          close()
          alert =
            "Connection failed. Check that the host is running, reachable and free. Pair again if its address or key changed."
        }
      }
    }
  }
  private enum Request:String {case frame, mic, mute, pairhop}
  private func send(_ op: Request, text: String? = nil) {
    guard let t = task else { return }
    var obj: [String: Any] = ["op": op.rawValue]
    if op == .frame { obj["pairhop"] = 1 }
    if let text { obj["text"] = text }
    guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
    t.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
  }
  private func handleTouchStatus(_ message: String) -> Bool {
    switch message {
    case "PH1:ready":
      touchControlAvailable = true
    case "PH1:control:on":
      if touchControlAvailable && touchControl == .requesting { touchControl = .granted }
      else if touchControlAvailable && touchControl == .viewOnly { send(.pairhop, text: "release control") }
    case "PH1:control:off": touchControl = .viewOnly
    default: return false
    }
    return true
  }
  func toggleTouchControl() {
    guard touchControlAvailable, image != nil, task != nil else { return }
    if touchControl == .viewOnly {
      touchControl = .requesting
      send(.pairhop, text: "request control")
    } else {
      stopTouchControl()
    }
  }
  func stopTouchControl() {
    guard touchControl != .viewOnly else { return }
    touchControl = .viewOnly
    send(.pairhop, text: "release control")
  }
  func sendTouch(_ action: TouchAction) {
    guard touchControl.isGranted, image != nil, task != nil else { return }
    send(.pairhop, text: action.command(display: 0))
  }
  func close() {
    stopTouchControl()
    touchControlAvailable = false
    mute()
    timeout?.cancel()
    timeout = nil
    task?.cancel(with: .goingAway, reason: nil)
    task = nil
    session?.invalidateAndCancel()
    session = nil
    image = nil
    selected = nil
  }
  func toggle() async {
    if speaking {
      mute()
      return
    }
    guard let t = task else { return }
    let allowed = await AVAudioApplication.requestRecordPermission()
    guard t === task, !speaking else { return }
    guard allowed else {
      alert = "Allow microphone access in iPhone Settings."
      return
    }
    let v = Voice()
    voice = v
    send(.mic)
    do {
      try v.start(t)
      speaking = true
    } catch {
      mute()
      alert = "Microphone unavailable."
    }
  }
  func mute() {
    if let v = voice {
      v.stop()
      voice = nil
      send(.mute)
    }
    speaking = false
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
