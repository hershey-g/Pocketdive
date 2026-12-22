// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import Foundation
import os

/// The pairing trace. Key lines are logged at notice level, so they persist and
/// `log show` prints them by default:
///   log show --predicate 'subsystem == "local.pocketdive.mac"' --last 30m
/// Chatty lines are info level: they show only with `--info` and are not kept.
///   log show --info --predicate 'subsystem == "local.pocketdive.mac"' --last 30m
///   log stream --level info --predicate 'subsystem == "local.pocketdive.mac"'
/// Lines are short words, counts and reasons. Never a link, key, digit, digest or T.
enum PairingTrace {
  static let logger = Logger(subsystem: "local.pocketdive.mac", category: "pairing")
  private static let keyLike = try! NSRegularExpression(pattern: "[A-Za-z0-9_+/=-]{32,}")
  /// A run of 6 or more digits could be a pairing code, so it is dropped. Two
  /// shapes are allowed because the helper prints them itself: a duration right
  /// before `ms` ("failed after 120001ms") and the value of `pid=`. The run is
  /// possessive so a longer run cannot be split to sneak past the `ms` check.
  private static let digitRun = try! NSRegularExpression(pattern: "(?<!pid=)(?<![0-9])[0-9]{6,}+(?!ms\\b)")
  /// Per-packet and per-frame lines: never traced, they would flood the log.
  static let noisyKinds: Set<String> = ["peak", "photo", "delay"]
  /// Kinds that repeat during a session. Logged at info level only.
  static let chattyKinds: Set<String> = ["web", "ice", "transport", "path"]

  /// A helper stderr line is forwarded only if it starts with "trace " and
  /// carries nothing key-like. Everything else the helper prints is dropped.
  static func helperLine(_ line: String) -> String? {
    guard line.hasPrefix("trace "), line.utf8.count <= 240 else { return nil }
    let text = String(line.dropFirst(6))
    let whole = NSRange(text.startIndex..., in: text)
    guard keyLike.firstMatch(in: text, range: whole) == nil,
      digitRun.firstMatch(in: text, range: whole) == nil,
      !text.contains("#pocket=")
    else { return nil }
    return "helper " + text
  }

  /// The first word of a helper line, and nothing that could be a value. The
  /// second word is kept only for the few lines whose value is a fixed word.
  static func lineKind(_ line: String) -> String {
    let words = line.split(separator: " ", maxSplits: 2).map(String.init)
    guard let kind = words.first else { return "empty" }
    let known: Set<String> = [
      "pocket", "code", "verify", "session", "error", "trust", "recovering", "pairing", "photo", "ready", "voice",
      "peak", "delay", "web", "confirm", "stop-listening", "ice", "transport", "path", "listening", "device", "xr-client",
    ]
    guard known.contains(kind) else { return "unknown" }
    let fixed: [String: Set<String>] = [
      "trust": ["seen", "revoked", "stored"],
      "verify": ["phone", "entry", "failed"],
      "error": ["pair", "audio", "access", "trust", "screen"],  // `error forget` is never printed (-forget has no panel)
      "session": ["-", "pocket", "trusted"],
      "recovering": ["0", "1"],
      "pairing": ["1"],
      "listening": ["trusted"],
    ]
    guard words.count > 1, let allowed = fixed[kind], allowed.contains(words[1]) else { return kind }
    if kind == "verify", words[1] == "failed" {
      let reason = words.count > 2 ? words[2] : ""
      return "verify failed " + (["wrong", "timeout", "left"].contains(reason) ? reason : "other")
    }
    return kind + " " + words[1]
  }
}

/// The reasons the helper gives for a failed six-digit check, and what the Mac says about each.
enum VerifyFailure: String {
  case wrong, timeout, left
  var notice: String {
    switch self {
    case .wrong: return "That code didn’t match. Scan a new code to try again."
    case .timeout: return "Took too long to enter the code. Scan a new code to try again."
    case .left: return "Your iPhone disconnected before the code was entered. Scan a new code to try again."
    }
  }
  /// A leftover failure message must not sit on the paired card.
  static func isFailureNotice(_ text: String) -> Bool {
    text == generic || text == couldNotPair || [VerifyFailure.wrong, .timeout, .left].contains { $0.notice == text }
  }
  static let generic = "The code didn’t match or pairing expired. Scan a new code to try again."
  static let couldNotPair = "Couldn’t pair. Check your connection and try again."
}

let forgetFailedNotice = "Couldn’t forget this iPhone. Try again."

/// The displays this Mac has right now, main display first. Empty when there
/// are none (a docked laptop with the lid closed, between monitors).
func currentDisplayIDs() -> [UInt32] {
  var ids = NSScreen.screens.compactMap {
    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
  if ids.isEmpty {
    var count: UInt32 = 0
    var active = [CGDirectDisplayID](repeating: 0, count: 16)
    if CGGetActiveDisplayList(16, &active, &count) == .success { ids = Array(active.prefix(Int(count))) }
  }
  let first = CGMainDisplayID()
  guard ids.contains(first) else { return ids }
  return [first] + ids.filter { $0 != first }
}

/// Runs the helper's one-shot `-forget` mode. T goes on stdin only.
@MainActor func sealForgetWithHelper(_ trust: String) async -> Bool {
  let p = Process()
  let control = Pipe()
  p.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/pocketdive-host")
  p.arguments = ["-forget"]
  var environment = ProcessInfo.processInfo.environment
  environment["POCKETDIVE_SITE"] = pocketdiveSite.absoluteString
  environment["POCKETDIVE_TURN_ACCESS"] = nil
  p.environment = environment
  p.standardInput = control
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
    let once = OnceFlag()
    p.terminationHandler = { task in
      if once.take() { done.resume(returning: task.terminationStatus == 0) }
    }
    do {
      try p.run()
      try control.fileHandleForWriting.write(contentsOf: Model.trustLine(trust))
      try? control.fileHandleForWriting.close()
    } catch {
      if once.take() { done.resume(returning: false) }
      if p.isRunning { p.terminate() }
      return
    }
    // The helper has its own 8 s limit. This only guards a hung process.
    DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
      if p.isRunning { p.terminate() }
    }
  }
}

final class OnceFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var used = false
  func take() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if used { return false }
    used = true
    return true
  }
}
