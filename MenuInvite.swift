// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation

struct MenuInvite {
  let endpoint: URL
  let origin: String
  let link: String
  let id: String
  private let key: SymmetricKey

  init?(_ text: String) {
    guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      url.user == nil, url.password == nil, url.query == nil, url.path == "/",
      let fragment = url.percentEncodedFragment,
      fragment.hasPrefix("pocket="),
      let raw = Self.decodeKey(String(fragment.dropFirst(7)))
    else { return nil }

    let production = url.scheme == "https" && url.port == nil && Self.sites.contains(url.host ?? "")
    #if DEBUG
      let loopback = url.scheme == "http" && url.host == "127.0.0.1" && url.port == 5173
    #else
      let loopback = false
    #endif
    guard production || loopback else { return nil }

    var api = url
    api.fragment = nil
    api.path = ""
    guard let origin = api.string else { return nil }
    api.path = "/api/pair"
    guard let endpoint = api.url else { return nil }
    self.endpoint = endpoint
    self.origin = origin
    link = origin + "/#" + fragment
    id = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
    key = SymmetricKey(data: raw)
  }

  func rekey(_ secret: String) -> MenuInvite? {
    MenuInvite(origin + "/#pocket=" + secret)
  }

  static func freshKey() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// pocketdive.ai, plus the host of a fork's own pairing site (PocketdiveSite in Info.plist).
  static let sites: Set<String> = {
    var hosts: Set<String> = ["pocketdive.ai"]
    if let value = Bundle.main.object(forInfoDictionaryKey: "PocketdiveSite") as? String,
      !value.contains("?"), !value.contains("#"), !value.contains("%"), !value.contains("["),
      let u = URLComponents(string: value), u.scheme == "https", u.port == nil,
      u.user == nil, u.password == nil, u.path.isEmpty || u.path == "/",
      let host = u.host, host.contains("."), host == host.lowercased()
    {
      hosts.insert(host)
    }
    return hosts
  }()

  private static func decodeKey(_ value: String) -> Data? {
    guard value.range(of: MenuTrust.keyPattern, options: .regularExpression) != nil,
      let bytes = Data(base64Encoded: value.replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/") + "="),
      bytes.count == 32
    else { return nil }
    return bytes
  }

  func seal<T: Encodable>(_ slot: String, _ value: T) throws -> String {
    let plain = try JSONEncoder().encode(value)
    let sealed = try AES.GCM.seal(plain, using: key, authenticating: Data(slot.utf8))
    guard let box = sealed.combined else { throw MenuPairError.invalid }
    return box.base64EncodedString()
  }

  func open<T: Decodable>(_ slot: String, _ value: String, as type: T.Type) throws -> T {
    guard let data = Data(base64Encoded: value) else { throw MenuPairError.invalid }
    let sealed = try AES.GCM.SealedBox(combined: data)
    let plain = try AES.GCM.open(sealed, using: key, authenticating: Data(slot.utf8))
    return try JSONDecoder().decode(type, from: plain)
  }
}

enum MenuPairError: LocalizedError {
  /// `ended` carries the close value the mailbox held (`end` or `forgot`).
  case expired, used, unavailable, invalid, ended(String)

  var errorDescription: String? {
    switch self {
    case .ended: "The Mac ended this session. Scan a fresh QR to reconnect."
    case .expired: "This code expired. Open the Pairhop menu and scan a fresh QR."
    case .used: "This code is already in use. Open the Pairhop menu and scan a fresh QR."
    case .unavailable: "Pairing is unavailable. Check your connection and try again."
    case .invalid: "Could not verify the Mac. Open the Pairhop menu and scan a fresh QR."
    }
  }
}

struct MenuDescription: Codable {
  let type: String
  let sdp: String
}

/// The sealed `answer` the phone writes. `native` is only present (true) on the first join from a
/// QR, so the Mac knows it may send a trust key. Never on a resume.
struct MenuAnswer: Encodable {
  let nonce: String
  let answer: MenuDescription
  var native: Bool?
  /// True exactly when `native` is sent. Tells the Mac this phone build tolerates a repeated
  /// trust welcome, so the helper may resend it. Absent on a resume and on older builds.
  var repeats: Bool?
  /// True exactly when `native` is sent. Tells the Mac this phone enters the code shown in the Mac
  /// menu instead of showing digits. Absent on a resume and on older builds (old helpers ignore it).
  var entry: Bool?
  /// The phone's name, cleaned (see MenuNames). Display only on the Mac. Sent on EVERY join, a resume
  /// included, and absent only when the name is missing. Old helpers ignore it.
  var device: String?
  /// True or absent. Asks a Mac that offered it to free its listener early if the connection is
  /// still stuck, because this phone will retry. Only on an eligible attempt (see MenuFastRetry).
  var fastRetry: Bool?

  /// The answer for one join. The three flags are first-join only; `device` is always included.
  static func make(
    nonce: String, answer: MenuDescription, resuming: Bool, device: String?, fastRetry: Bool = false
  ) -> MenuAnswer {
    MenuAnswer(
      nonce: nonce, answer: answer, native: MenuTrust.nativeFlag(resuming: resuming),
      repeats: MenuTrust.repeatsFlag(resuming: resuming), entry: MenuTrust.entryFlag(resuming: resuming),
      device: MenuNames.clean(device), fastRetry: fastRetry ? true : nil)
  }
}

/// One early retry, for the first attempt of a saved Start session and the first resume after each
/// valid welcome. Failed attempts never restore it.
struct MenuFastRetry {
  /// The page's 8 s timer, the reconnect backoff (up to 2 s here), the 10 s a new attempt needs
  /// (MenuTrust.savedBudget) and a few seconds for the answer and wake requests.
  static let neededSeconds = 23.0
  private var started = false
  private var rearmed = false
  private var eligible = false

  /// Call once as each reconnect attempt starts.
  mutating func attempt(savedStart: Bool) {
    eligible = rearmed || (savedStart && !started)
    rearmed = false
    started = true
  }

  /// Call on a valid welcome: the next attempt is the first resume of an approved session.
  mutating func welcomed() {
    rearmed = true
    eligible = false
  }

  /// Whether this attempt's answer opts in. `remaining` is what is left of the reconnect window.
  func optsIn(offered: Bool?, resuming: Bool, remaining: Double?) -> Bool {
    guard eligible, resuming, offered == true, let remaining else { return false }
    return remaining >= Self.neededSeconds
  }
}

/// Names are display only and never used for any trust decision. Cleaned on both receiving sides:
/// control, newline and bidi override characters are dropped, the rest is trimmed and capped at 64
/// characters (Unicode scalars, as the Go helper counts runes). Empty means missing.
enum MenuNames {
  static let maxLength = 64
  static let fallbackMac = "Your Mac"

  private static let bidi: Set<UInt32> = [
    0x061C, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069,
  ]

  static func clean(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let kept = raw.unicodeScalars.filter { scalar in
      switch scalar.properties.generalCategory {
      case .control, .lineSeparator, .paragraphSeparator: return false
      default: return !bidi.contains(scalar.value)
      }
    }
    let trimmed = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
    let capped = String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(maxLength)))
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return capped.isEmpty ? nil : capped
  }
}

/// How the Mac was reached. The page reports only these two words; anything else is nothing.
enum MenuRoute: String, Equatable {
  case local, internet

  init?(report: String?) {
    guard let report, let route = MenuRoute(rawValue: report) else { return nil }
    self = route
  }

  var label: String { self == .local ? "Same network" : "Over the internet" }
}

/// The trusted Mac's name, kept next to the trusted id so it never shows for a different Mac.
/// UserDefaults is fine: a name is not a secret. Never logged.
enum MenuTrustedName {
  static let nameKey = "pocketdive.trustedName"
  static let idKey = "pocketdive.trustedNameID"
  static let timeKey = "pocketdive.trustedTime"
  static let routeKey = "pocketdive.trustedRoute"

  /// Only a session that is on the trusted Mac may name it: it began from the trusted key, or it holds
  /// (saved, or already had) the saved key. A session kept on "Keep current" must not rename it.
  static func mayRecord(beganTrusted: Bool, holdsSavedKey: Bool) -> Bool { beganTrusted || holdsSavedKey }

  /// Missing or empty never overwrites a good name for the same Mac. A different trusted Mac with no
  /// name drops the old one, so it can never be shown for the new Mac.
  static func record(_ reported: String?, trustedID: String, in defaults: UserDefaults = .standard) {
    // A different trusted Mac starts clean first: its name call must never leave the old Mac's time or route behind.
    if defaults.string(forKey: idKey) != trustedID { clear(in: defaults) }
    if let name = MenuNames.clean(reported) {
      defaults.set(name, forKey: nameKey)
      defaults.set(trustedID, forKey: idKey)
    }
  }

  static func shown(trustedID: String?, in defaults: UserDefaults = .standard) -> String {
    guard let trustedID, defaults.string(forKey: idKey) == trustedID,
      let name = MenuNames.clean(defaults.string(forKey: nameKey))
    else { return MenuNames.fallbackMac }
    return name
  }

  static func clear(in defaults: UserDefaults = .standard) {
    for key in [nameKey, idKey, timeKey, routeKey] { defaults.removeObject(forKey: key) }
  }

  /// When the trusted Mac was last connected and how it was reached. Display only, same rules as the name:
  /// tied to the trusted id, a different Mac starts clean, Forget clears it. `newConnection` is the first write
  /// of a connection: its route is exactly what is known now, so an unknown route shows nothing and never the
  /// previous connection's. Later writes in the same connection keep a route already learned when theirs is nil.
  static func recordConnection(
    at time: Date?, route: MenuRoute?, trustedID: String, newConnection: Bool,
    in defaults: UserDefaults = .standard
  ) {
    if defaults.string(forKey: idKey) != trustedID { clear(in: defaults) }
    defaults.set(trustedID, forKey: idKey)
    if let time { defaults.set(time.timeIntervalSince1970, forKey: timeKey) }
    if let route {
      defaults.set(route.rawValue, forKey: routeKey)
    } else if newConnection {
      defaults.removeObject(forKey: routeKey)
    }
  }

  /// A write is allowed only while this trusted id is still the saved one and this session did not see the
  /// trust deleted. Stops close() from writing details back after Forget or a forgotten close cleared them.
  /// `savedID` is Vault.trustedID() (the saved item's id, nil when nothing is saved).
  static func mayWrite(trustedID: String, savedID: String?, trustDeleted: Bool) -> Bool {
    !trustDeleted && savedID == trustedID
  }

  /// What the viewer records, in its real call order: the name first, then the connection. Returns whether
  /// anything was written.
  @discardableResult
  static func recordSession(
    name: String?, time: Date?, route: MenuRoute?, trustedID: String, savedID: String?, trustDeleted: Bool,
    newConnection: Bool, in defaults: UserDefaults = .standard
  ) -> Bool {
    guard mayWrite(trustedID: trustedID, savedID: savedID, trustDeleted: trustDeleted) else { return false }
    record(name, trustedID: trustedID, in: defaults)
    recordConnection(at: time, route: route, trustedID: trustedID, newConnection: newConnection, in: defaults)
    return true
  }

  /// The quiet line under the Mac's name, or nil when nothing is known for this trusted Mac.
  static func detail(
    trustedID: String?, now: Date = .now, calendar: Calendar = .current, locale: Locale = .current,
    in defaults: UserDefaults = .standard
  ) -> String? {
    guard let trustedID, defaults.string(forKey: idKey) == trustedID else { return nil }
    let time = (defaults.object(forKey: timeKey) as? Double).map { Date(timeIntervalSince1970: $0) }
    let route = MenuRoute(report: defaults.string(forKey: routeKey))
    return MenuTrust.lastConnectedLine(time: time, route: route, now: now, calendar: calendar, locale: locale)
  }
}

/// Failures shown on an approved or trusted session (see MenuTrust.message).
enum MenuNotice: Equatable {
  case unverified, viewerClosed, connectionEnded, couldNotConnect, noScreenRecording
}

enum MenuHome: Equatable { case connect, pair, session }

/// What a forgotten (or ordinary) close means for the saved trusted Mac.
struct MenuForgottenHandling: Equatable {
  var deleteTrusted: Bool
  var message: String?
}

/// What to do with a trust key that a welcome carried.
enum MenuWelcomeTrust: Equatable { case ignore, save, resendAck }

/// The trusted Keychain item, as the swap needs it. The real one lives in Link.swift.
protocol TrustedItems: AnyObject {
  func exists(_ account: String) -> Bool
  func add(_ account: String, link: String, id: String) throws
  func delete(_ account: String)
  func rename(_ from: String, to: String) throws
}

/// Signaling waits in milliseconds. A resume's Mac is already awake, so the first few waits are short.
enum MenuPace {
  static let quick = [120, 200, 320]

  /// The wait after the empty offer read number `miss` (from 0).
  static func offerDelay(resuming: Bool, miss: Int) -> Int {
    resuming && quick.indices.contains(miss) ? quick[miss] : 500
  }

  /// The waits between hello posts answered 410. A resume keeps the same 25.3 s total as 23 waits of 1.1 s.
  static func helloDelays(resuming: Bool) -> [Int] {
    resuming ? quick + Array(repeating: 1100, count: 22) + [460] : [350, 650, 900, 1250, 1650]
  }
}

/// Pure deciders for the trusted iPhone flow. The long-lived trust key T works like a recovery
/// key: its invite is origin + "/#pocket=" + T. Nothing here logs or stores a key.
enum MenuTrust {
  /// \z is a true end of string. ICU's $ also matches before a trailing newline.
  static let keyPattern = "^[A-Za-z0-9_-]{43}\\z"

  static func awaitingSavedMac(beganTrusted: Bool, everApproved: Bool) -> Bool {
    beganTrusted && !everApproved
  }

  // Reserve time for another wake if the Mac consumed the first one
  // but failed to create the signaling room. A live room gets a full
  // handshake even if hello arrived just before the retry window closed.
  static let wakeSeconds = 40
  static func savedBudget(remaining: Double, answered: Bool) -> Int? {
    if answered { return 25 }
    guard remaining >= 10 else { return nil }
    return min(24, Int(remaining.rounded(.up)))
  }

  static let unreachableMessage =
    "Unlock your Mac and make sure Pairhop is open. Then tap Start session again."
  static let forgottenMessage = "This Mac forgot your iPhone. Scan a fresh QR to pair again."
  static let connectLabel = "Start session"
  /// The Face ID prompt text for Start session.
  static let startReason = "Start your session"
  static let pairedTitle = "Paired computer"
  static let forgetLabel = "Forget this Mac"

  static let forgetUnsentMessage =
    "Forgot it here. Your Mac didn't get the message, use Forget on the Mac too."
  static let saveFailedMessage =
    "Couldn't save this Mac for one tap connect. Scan a QR to pair next time."
  static let replaceTitle = "Replace your trusted Mac?"
  static let replaceMessage =
    "If this is the same Mac, tap Replace. Another Mac you trusted before will forget this iPhone."

  /// A pending Replace may only be carried out on the original code-approved connection (the one
  /// whose welcome carried the key), still live. Any suspend, reconnect, interruption or close
  /// changes the generation or the state and cancels it, leaving the old trusted Mac untouched.
  static func replaceStillValid(
    pendingGeneration: Int, currentGeneration: Int, closed: Bool, resumed: Bool
  ) -> Bool {
    !closed && !resumed && pendingGeneration == currentGeneration
  }

  /// Only a phone with no passcode may keep the trusted key without the Face ID / passcode lock.
  /// Any other failure to save under that lock must fail, not fall back. passcodeNotSet is
  /// LAError -5 in the LocalAuthentication error domain.
  static func mayStoreUnprotected(errorDomain: String?, errorCode: Int?) -> Bool {
    errorDomain == "com.apple.LocalAuthentication" && errorCode == -5
  }

  /// A different Mac is already trusted, so replacing it needs the user's say. The same Mac
  /// (same mailbox id) refreshes silently.
  static func needsReplaceConfirmation(savedID: String?, newID: String) -> Bool {
    guard let savedID, !savedID.isEmpty else { return false }
    return savedID != newID
  }

  /// `"native": true` goes into the answer only on the first join, never on a resume.
  static func nativeFlag(resuming: Bool) -> Bool? { resuming ? nil : true }

  /// `"repeats": true` is sent exactly when `native` is: first join only, never on a resume.
  static func repeatsFlag(resuming: Bool) -> Bool? { nativeFlag(resuming: resuming) }

  /// `"entry": true` is sent exactly when `native` is: first join only, never on a resume.
  static func entryFlag(resuming: Bool) -> Bool? { nativeFlag(resuming: resuming) }

  /// How long the phone waits for the digits to be typed on the Mac. The Mac waits 90 s from
  /// `verify phone`, so the phone must outlast it and let the Mac's own failure arrive first.
  static let digitWaitSeconds = 100
  static let macDigitWaitSeconds = 90

  /// Confirm to the Mac with `{"type":"trusted"}` only when this welcome carried a trust key, the
  /// connection is not a resume, and the phone now holds that key (saved, or the same Mac was
  /// already saved). Never after a failed save or a declined Replace.
  static func shouldSendTrusted(welcomeCarriedTrust: Bool, resumed: Bool, saved: Bool) -> Bool {
    welcomeCarriedTrust && !resumed && saved
  }

  /// True only for exactly `end` (the phone ended the mailbox) or `forgot` (the Mac forgot the phone).
  static func closeMeansForgotten(_ value: String) -> Bool {
    value == "end" || value == "forgot"
  }

  /// A forgotten close on the trusted mailbox deletes the trusted item and says so. Anything else
  /// (no close, another value, or a session that is not on the trusted mailbox) never deletes it.
  static func handleClose(_ value: String?, mailboxIsTrusted: Bool) -> MenuForgottenHandling {
    guard mailboxIsTrusted, let value, closeMeansForgotten(value) else {
      return MenuForgottenHandling(deleteTrusted: false, message: nil)
    }
    return MenuForgottenHandling(deleteTrusted: true, message: forgottenMessage)
  }

  /// `savedKey` is the key this session already holds (nil if none, or the save failed).
  /// save: first sight of a valid key. resendAck: the same key again. ignore: anything else.
  static func onWelcome(trust: String?, resumed: Bool, savedKey: String?) -> MenuWelcomeTrust {
    guard !resumed, let trust, isKey(trust) else { return .ignore }
    guard let savedKey else { return .save }
    return savedKey == trust ? .resendAck : .ignore
  }

  static let trustedAccount = "menu-trusted"
  /// Left over from an older build that staged the new key here. Nothing reads it; only cleared.
  static let stagingAccount = "menu-trusted-new"
  /// Where the old key waits while a swap is in flight.
  static let backupAccount = "menu-trusted-old"

  /// Puts the new trusted key in place without ever losing the old one. The old item is moved to
  /// the backup account (same access control; on a .userPresence item that may need the
  /// caller's authenticated context, see Vault.saveTrusted), the new one is added with its full
  /// access control, and only then does the backup go. If the add fails the old item is moved
  /// back, so `trustedAccount` holds the old key on any failure. Never updates an item in place,
  /// because an update keeps the existing item's weaker access class.
  static func swapTrusted(link: String, id: String, in items: TrustedItems) throws {
    // An interrupted earlier swap may have left the old key only in the backup account.
    if items.exists(backupAccount), !items.exists(trustedAccount) {
      try? items.rename(backupAccount, to: trustedAccount)
    }
    if items.exists(backupAccount), items.exists(trustedAccount) { items.delete(backupAccount) }

    let hadOld = items.exists(trustedAccount)
    if hadOld { try items.rename(trustedAccount, to: backupAccount) }
    do {
      try items.add(trustedAccount, link: link, id: id)
    } catch {
      if hadOld {
        for _ in 0..<3 {
          if (try? items.rename(backupAccount, to: trustedAccount)) != nil { break }
        }
      }
      throw error
    }
    items.delete(backupAccount)
  }

  /// Run before any read of the trusted slot. If the app died between the rename and the add of a
  /// swap, the old key sits only in the backup account: put it back. If both exist the swap
  /// finished (or the new key is the live one), so the backup is stale and goes.
  static func recoverTrusted(in items: TrustedItems) {
    guard items.exists(backupAccount) else { return }
    if items.exists(trustedAccount) {
      items.delete(backupAccount)
    } else {
      try? items.rename(backupAccount, to: trustedAccount)
    }
  }

  /// Forget: no copy of the trusted key may stay, in the real slot, the old staging slot or the backup.
  static func clearTrusted(in items: TrustedItems) {
    for account in [trustedAccount, stagingAccount, backupAccount] { items.delete(account) }
  }

  /// Whether a welcome's key should raise the Replace question. Not while a question is open, not
  /// while a Replace for this same key is in flight (the Mac repeats its welcome every few
  /// seconds and the phone has not saved the key yet), and not for a key answered Keep.
  static func shouldAskReplace(welcomeKey: String, questionOpen: Bool, replacingKey: String?, declinedKey: String?)
    -> Bool
  {
    !questionOpen && replacingKey != welcomeKey && declinedKey != welcomeKey
  }

  static func isKey(_ value: String) -> Bool {
    value.range(of: keyPattern, options: .regularExpression) != nil
  }

  /// The trusted invite for a key the Mac sent, on the pairing invite's own origin. Nil unless
  /// the key is well formed and the origin is allowed exactly as given.
  static func invite(trust: String, origin: String) -> MenuInvite? {
    guard isKey(trust), let invite = MenuInvite(origin + "/#pocket=" + trust), invite.origin == origin
    else { return nil }
    return invite
  }

  /// Save a welcome's trust key only if it is well formed and nothing is saved yet this session.
  static func shouldStore(welcomeTrust: String?, alreadySaved: Bool) -> Bool {
    guard !alreadySaved, let welcomeTrust else { return false }
    return isKey(welcomeTrust)
  }

  /// Whether End or Close should seal close=end into the current recovery mailbox. Never for the
  /// trusted mailbox itself (only Forget this Mac revokes it). Links and bare keys both compare.
  static func revokeOnEnd(current: String, trusted: String?) -> Bool {
    guard let trusted else { return true }
    let a = bareKey(current)
    return a.isEmpty || a != bareKey(trusted)
  }

  /// True whenever a trusted Mac is saved, because Start session on home reaches it whatever this
  /// session did (kept the old Mac on Replace, ended before answering, or never saw a trust key).
  /// `holdsKey`: this session saved (or already had) the key, even if the Keychain query is slow to say so.
  /// `trustDeleted`: this session just saw the trusted Mac delete or forget the phone.
  static func canReconnect(savedTrusted: Bool, holdsKey: Bool, trustDeleted: Bool) -> Bool {
    !trustDeleted && (savedTrusted || holdsKey)
  }

  /// Errors on an approved or trusted session never ask for a new QR while a trusted Mac is saved.
  /// `pairing` is a first pairing still in flight (no recovery key yet): it keeps the scan wording.
  static func message(_ notice: MenuNotice, canReconnect: Bool, pairing: Bool) -> String {
    let start = canReconnect && !pairing
    let hint = start ? " Tap Start session to try again." : " Scan a fresh QR."
    switch notice {
    case .unverified: return "The screen session could not be verified." + hint
    case .viewerClosed: return "The screen viewer closed." + hint
    case .connectionEnded: return "The connection ended before approval." + hint
    case .couldNotConnect: return "Could not connect to the Mac." + hint
    case .noScreenRecording:
      return "Allow Pairhop to record the screen in Mac System Settings, then "
        + (start ? "tap Start session." : "scan again.")
    }
  }

  static func macEndedMessage(canReconnect: Bool) -> String {
    canReconnect
      ? "The Mac ended this session. Tap Start session to reconnect."
      : "The Mac ended this session. Scan a fresh QR to reconnect."
  }

  static func waitingMessage(canReconnect: Bool) -> String {
    canReconnect
      ? "The Mac is still unreachable. Retry when it is online, or end the session, then tap Start session."
      : "The Mac is still unreachable. Retry when it is online, or end the session to pair again."
  }

  static func helpEndNote(canReconnect: Bool) -> String {
    canReconnect
      ? "Pause turns everything off without ending the session. End session closes it, and Start session on the home screen brings it back."
      : "Pause turns everything off without ending the session. End session means scanning a new QR next time."
  }

  static func voiceRestartStep(canReconnect: Bool) -> (title: String, body: String) {
    canReconnect
      ? ("Start the session again.", "End this session, then tap Start session so voice is on.")
      : ("Scan the new code.", "End this session and scan again so voice is on.")
  }

  /// "Last connected today 1:45 PM \u{00b7} Same network". Parts that are not known are left out; nothing known is nil.
  static func lastConnectedLine(
    time: Date?, route: MenuRoute?, now: Date, calendar: Calendar, locale: Locale
  ) -> String? {
    var parts: [String] = []
    if let time {
      let when: String
      if time >= now || calendar.isDate(time, inSameDayAs: now) {
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateStyle = .none
        f.timeStyle = .short
        let clock = f.string(from: time).replacingOccurrences(of: "\u{202f}", with: " ")
          .replacingOccurrences(of: "\u{00a0}", with: " ")
        when = "today " + clock
      } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
        calendar.isDate(time, inSameDayAs: yesterday)
      {
        when = "yesterday"
      } else {
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        let sameYear = calendar.component(.year, from: time) == calendar.component(.year, from: now)
        f.setLocalizedDateFormatFromTemplate(sameYear ? "MMMd" : "MMMdy")
        when = f.string(from: time)
      }
      parts.append("Last connected " + when)
    }
    if let route { parts.append(route.label) }
    return parts.isEmpty ? nil : parts.joined(separator: " \u{00b7} ")
  }

  /// The line under "Computers". A trusted Mac counts as paired, so it never says "No paired computers".
  static func homeSubtitle(trusted: Bool, savedCount: Int) -> String {
    let total = savedCount + (trusted ? 1 : 0)
    return total == 0 ? "No paired computers" : String(total) + " paired \u{00b7} Choose a computer"
  }

  static func home(hasTrusted: Bool, hasSession: Bool) -> MenuHome {
    if hasSession { return .session }
    return hasTrusted ? .connect : .pair
  }

  private static func bareKey(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let marker = trimmed.range(of: "#pocket=") else { return trimmed }
    return String(trimmed[marker.upperBound...])
  }
}

// MARK: - Pairing survives leaving the app

/// Where a pairing stands, as far as the app lifecycle cares. No UIKit, so it compiles in tests.
enum MenuPairingPhase: Equatable { case idle, connecting, verifying, approved, failed }

enum MenuScene: Equatable { case active, inactive, background }

/// What the scene handler does when the app changes scene.
struct MenuScenePlan: Equatable {
  /// The privacy cover (everything that is not active).
  var coverScreen: Bool
  /// Camera, mic and voice stop (everything that is not active).
  var stopCapture: Bool
  /// link.close()
  var closeLink: Bool
  /// menu?.suspend()
  var suspendViewer: Bool
  /// A UIApplication background task is held.
  var holdBackgroundTask: Bool
}

enum MenuPairingLifecycle {
  static let lostWhileAwayMessage =
    "Pairhop closed before the code was entered. Paste the link or scan the QR again."
  static let verifyHint =
    "Type this code on your Mac. You can switch apps, Pairhop stays connected."

  static func plan(scene: MenuScene, pairing: MenuPairingPhase) -> MenuScenePlan {
    let away = scene != .active
    let pairingInFlight = pairing == .connecting || pairing == .verifying
    // Only a full background ends things, and only when no pairing is waiting for the code.
    let end = scene == .background && !pairingInFlight
    return MenuScenePlan(
      coverScreen: away, stopCapture: away,
      closeLink: end, suspendViewer: end,
      holdBackgroundTask: scene == .background && pairingInFlight)
  }

  static let didntApproveMessage =
    "The Mac didn’t approve this session. Scan a fresh QR and check the six digits."

  /// What a pairing connection end says while the six digits are on screen. `reason` is what the
  /// page reported ("host" is the Mac itself ending, "connection" is the link dropping). Nil when
  /// the digits were not showing, so the caller keeps its own handling.
  static func endedMessage(reason: String?, pairing: MenuPairingPhase, wasAway: Bool) -> String? {
    guard pairing == .verifying else { return nil }
    // The Mac closes right after a rejected code, so only a dropped connection while the app was
    // away is blamed on the app leaving. An explicit host end is the Mac's decision.
    if reason != "host", wasAway {
      return lossMessage(pairing: pairing, wasAway: true, error: nil)
    }
    return didntApproveMessage
  }

  /// What to do when the pairing phase changes. When the pairing finishes (approved, failed) while
  /// the app is in the background, nothing is holding the app open any more, so today's background
  /// behavior applies: close the link and suspend the viewer, and resume() rebuilds on return.
  /// Nil when nothing needs to happen.
  static func onPairingChange(scene: MenuScene, from: MenuPairingPhase, to: MenuPairingPhase)
    -> MenuScenePlan?
  {
    let was = from == .connecting || from == .verifying
    let still = to == .connecting || to == .verifying
    guard scene == .background, was, !still else { return nil }
    return plan(scene: .background, pairing: to)
  }

  /// What to do with the viewer once a pairing has changed, scene considered. An approval in the
  /// background must not suspend at once: the page is still sending the trust ack, and closing the
  /// peer first drops it (the Mac would never hear `trust stored`).
  enum PairingEnd: Equatable { case none, suspendNow, suspendAfterTrust }

  static func afterPairingChange(scene: MenuScene, from: MenuPairingPhase, to: MenuPairingPhase)
    -> PairingEnd
  {
    guard let plan = onPairingChange(scene: scene, from: from, to: to), plan.suspendViewer else {
      return .none
    }
    return to == .approved ? .suspendAfterTrust : .suspendNow
  }

  /// The phase the background task follows. While an approval in the background waits for its
  /// trust ack, the task is still needed, so the pairing counts as in flight.
  static func holdPhase(pairing: MenuPairingPhase, winddownHolding: Bool) -> MenuPairingPhase {
    pairing == .approved && winddownHolding ? .verifying : pairing
  }

  /// What a pairing deadline says. A deadline that fires after the app was away (typically right
  /// on return, since the clock ran while suspended) is the app leaving, not a slow Mac.
  static func deadlineMessage(pairing: MenuPairingPhase, wasAway: Bool, fallback: String) -> String {
    lossMessage(pairing: pairing, wasAway: wasAway, error: nil) ?? fallback
  }

  /// What the screen says when the pairing connection is lost. `wasAway`: the app left the
  /// foreground at some point since the pairing started.
  static func lossMessage(pairing: MenuPairingPhase, wasAway: Bool, error: MenuPairError?) -> String? {
    if wasAway, pairing == .connecting || pairing == .verifying {
      switch error {
      case nil, .expired?, .unavailable?: return lostWhileAwayMessage
      default: break
      }
    }
    return error?.errorDescription
  }
}

/// Holds one background task for the whole pairing, ends it exactly once.
final class MenuBackgroundHold {
  private let begin: (_ onExpiry: @escaping () -> Void) -> Int?
  private let end: (Int) -> Void
  private var token: Int?
  /// Bumps with every begin so an expiry from an older task cannot end a newer one.
  private var generation = 0
  /// True while a pairing is in flight, so an ended or refused task is not retried on repeats.
  private var inFlight = false
  /// True while `begin` has not returned its token yet.
  private var beginning = false
  /// The generation whose expiry fired before its token was known.
  private var expiredEarly: Int?
  var isHolding: Bool { token != nil }

  init(begin: @escaping (_ onExpiry: @escaping () -> Void) -> Int?, end: @escaping (Int) -> Void) {
    self.begin = begin
    self.end = end
  }

  deinit {
    if let t = token { end(t) }
  }

  func pairing(_ phase: MenuPairingPhase) {
    switch phase {
    case .connecting, .verifying:
      guard !inFlight else { return }
      inFlight = true
      generation += 1
      let mine = generation
      beginning = true
      let started = begin { [weak self] in self?.expired(mine) }
      beginning = false
      guard let started else { return }
      if expiredEarly == mine {
        // The system expired the task before begin returned. End it now that its token is known.
        expiredEarly = nil
        end(started)
      } else {
        token = started
      }
    case .approved, .failed, .idle:
      inFlight = false
      release()
    }
  }

  private func expired(_ mine: Int) {
    guard mine == generation else { return }
    if beginning {
      expiredEarly = mine
      return
    }
    release()
  }

  private func release() {
    guard let t = token else { return }
    token = nil
    end(t)
  }
}

/// An approval that arrives while the app is in the background. The connection stays up, and so
/// does the background task, until the trust ack has been sent and has had a moment to flush, or a
/// short cap passes when no trust key comes (a browser or non-trust pairing). Then the viewer
/// suspends like today's background behavior. Pure: the viewer runs the timers.
struct MenuApprovalWinddown: Equatable {
  enum Step: Equatable { case idle, waitingForTrust, flushing }
  enum Action: Equatable { case none, startCap(seconds: Double), startFlush(seconds: Double), suspendNow }

  static let capSeconds = 5.0
  static let flushSeconds = 0.4

  private(set) var step = Step.idle
  var holding: Bool { step != .idle }

  mutating func approved(scene: MenuScene) -> Action {
    guard scene == .background, step == .idle else { return .none }
    step = .waitingForTrust
    return .startCap(seconds: Self.capSeconds)
  }

  /// `confirmTrusted()` went to the page. Give it a moment to reach the Mac, then suspend.
  mutating func trustAckSent() -> Action {
    guard step == .waitingForTrust else { return .none }
    step = .flushing
    return .startFlush(seconds: Self.flushSeconds)
  }

  /// The cap or the flush timer fired.
  mutating func timerFired() -> Action {
    guard step != .idle else { return .none }
    step = .idle
    return .suspendNow
  }

  /// The app came back, the viewer closed or suspended some other way.
  mutating func reset() { step = .idle }
}

/// What the phone does when a legacy helper (build 8 to 10) sends `verify` anyway.
struct MenuVerifyHandling: Equatable {
  var showDigits: Bool
  var discardTypedCode: Bool
}

/// The code the person reads in the Mac menu and types on the phone. Pure logic, no UIKit. The code is
/// never logged, traced or stored here.
enum MenuCodeEntry {
  static let prompt = "Enter the code shown in the Pairhop menu on your Mac."
  static let checking = "Checking\u{2026}"
  static let wrongCode = "That code didn\u{2019}t match. Open the Pairhop menu for a new code."

  /// ASCII 0-9 only, the first six kept.
  static func digits(_ raw: String) -> String {
    String(String.UnicodeScalarView(raw.unicodeScalars.filter { $0.value >= 0x30 && $0.value <= 0x39 }.prefix(6)))
  }

  /// "123-456": the hyphen only once a 4th digit exists.
  static func field(_ raw: String) -> String {
    let all = digits(raw)
    guard all.count > 3 else { return all }
    return all.prefix(3) + "-" + all.dropFirst(3)
  }

  static func isComplete(_ raw: String) -> Bool { digits(raw).count == 6 }

  /// Return or Go: the six digits when complete, else nil.
  static func submission(_ raw: String) -> String? { isComplete(raw) ? digits(raw) : nil }

  /// One attempt per QR: complete and nothing sent yet.
  static func canSubmit(_ raw: String, alreadySent: Bool) -> Bool { !alreadySent && isComplete(raw) }

  /// The data channel message, exactly `{"type":"code","code":"NNNNNN"}`.
  static func message(_ typed: String) -> String? {
    guard let code = submission(typed) else { return nil }
    return #"{"type":"code","code":"\#(code)"}"#
  }

  /// A legacy `verify` shows today's digits screen and drops anything typed.
  static func onVerify(declaredEntry: Bool) -> MenuVerifyHandling {
    MenuVerifyHandling(showDigits: true, discardTypedCode: declaredEntry)
  }

  /// A session that ends after a code went out and before approval means the Mac refused it.
  static func endedMessage(codeSent: Bool, approved: Bool) -> String? {
    codeSent && !approved ? wrongCode : nil
  }

  /// Same, but only for the Mac ending the session itself (`host`). A dropped `connection` is not a verdict on the
  /// code: it goes through the lost and lost-while-away messages instead.
  static func endedMessage(codeSent: Bool, approved: Bool, reason: String?) -> String? {
    reason == "host" ? endedMessage(codeSent: codeSent, approved: approved) : nil
  }

  /// Where a first join stands, for its deadline.
  enum Stage: Equatable { case connecting, fieldShowing, codeSent }

  static let timeoutMessage =
    "Your Mac didn\u{2019}t confirm the code in time. Open the Pairhop menu for a new code."

  /// The 45 s connect deadline must not cover typing. Once the code field is up, and again once the code went out,
  /// the phone waits as long as it does for legacy digits (the Mac's verify window is 90 s).
  static func deadlineSeconds(stage: Stage, base: Int) -> Int {
    stage == .connecting ? base : MenuTrust.digitWaitSeconds
  }

  /// What the deadline says. `fallback` is the plain "your Mac didn't answer" text for the connecting stage.
  static func timeoutText(stage: Stage, fallback: String) -> String {
    stage == .connecting ? fallback : timeoutMessage
  }

  /// Auto-submit the moment the sixth digit is in (the number pad has no Return), once.
  static func shouldAutoSubmit(old: String, new: String, alreadySent: Bool) -> Bool {
    !alreadySent && isComplete(new) && !isComplete(old)
  }

  enum ApprovalFrom: Equatable { case connecting, verify, reconnecting }

  /// An approval or capabilities message straight from `connecting` is only valid once the page sent the code.
  static func acceptsApproval(from: ApprovalFrom, codeSent: Bool) -> Bool {
    from != .connecting || codeSent
  }

  /// The code field is for a first join that is still connecting. Never on a resume, a recovery or once closed.
  static func showsField(closed: Bool, resumed: Bool, hasRecovery: Bool, connecting: Bool) -> Bool {
    connecting && !closed && !resumed && !hasRecovery
  }
}

/// A bounded hold of an approved session while the person is in another app: one named background
/// task and one timer, ended exactly once. Pure: the viewer supplies the task, timer and clock.
final class MenuSwitchGrace {
  /// The timer plus the flush stays within 17 s.
  static let holdSeconds = 16.5
  static let flushSeconds = 0.5

  private let begin: (_ onExpiry: @escaping () -> Void) -> Int?
  private let end: (_ token: Int, _ flush: Bool) -> Void
  private let schedule: (_ seconds: Double, _ fire: @escaping () -> Void) -> () -> Void
  private let now: () -> Double
  private var token: Int?
  private var deadline: Double?
  private var cancelTimer: (() -> Void)?
  private var onTimeout: (() -> Void)?
  /// Bumps on every hold and every release, so a late timer or expiry does nothing.
  private var generation = 0
  private var beginning = false
  private var expiredEarly = false
  var isHolding: Bool { token != nil }

  init(
    begin: @escaping (_ onExpiry: @escaping () -> Void) -> Int?,
    end: @escaping (_ token: Int, _ flush: Bool) -> Void,
    schedule: @escaping (_ seconds: Double, _ fire: @escaping () -> Void) -> () -> Void,
    now: @escaping () -> Double
  ) {
    self.begin = begin
    self.end = end
    self.schedule = schedule
    self.now = now
  }

  deinit {
    cancelTimer?()
    if let token { end(token, false) }
  }

  /// Only a live, approved session that can reconnect later is worth holding.
  static func eligible(active: Bool, closed: Bool, approved: Bool, resumable: Bool) -> Bool {
    active && !closed && approved && resumable
  }

  /// Granted control is released on leaving the foreground. A grant that answers a pending request
  /// while away (inactive or background) is kept for the return.
  static func releasesControl(from: MenuScene, to: MenuScene, granted: Bool) -> Bool {
    from == .active && to != .active && granted
  }

  /// False: nothing is held (refused or already over), so the caller suspends now.
  /// Leaving again while holding never extends the deadline.
  func leave(onTimeout: @escaping () -> Void) -> Bool {
    if let deadline { return now() < deadline }
    generation += 1
    let mine = generation
    beginning = true
    expiredEarly = false
    let started = begin { [weak self] in self?.finish(mine, flush: false) }
    beginning = false
    guard let started else { return false }
    if expiredEarly {
      end(started, false)
      return false
    }
    token = started
    deadline = now() + Self.holdSeconds
    self.onTimeout = onTimeout
    cancelTimer = schedule(Self.holdSeconds) { [weak self] in self?.finish(mine, flush: true) }
    return true
  }

  /// The app is active again. False when the hold ran out without its timer firing.
  func comeBack() -> Bool {
    let late = deadline.map { now() >= $0 } ?? false
    cancel()
    return !late
  }

  /// Suspended or closed some other way. The timeout handler is not called.
  func cancel() {
    release(flush: true)
  }

  private func finish(_ mine: Int, flush: Bool) {
    guard mine == generation else { return }
    if beginning {
      expiredEarly = true
      return
    }
    let handler = onTimeout
    let held = take()
    handler?()
    if let held { end(held, flush) }
  }

  private func release(flush: Bool) {
    if let held = take() { end(held, flush) }
  }

  private func take() -> Int? {
    generation += 1
    cancelTimer?()
    cancelTimer = nil
    onTimeout = nil
    deadline = nil
    defer { token = nil }
    return token
  }
}
