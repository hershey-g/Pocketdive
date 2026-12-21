// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// Pairing for a Mac the person reaches over Tailscale or a remote desktop,
/// with no menu open and the phone far away. A local command starts a QR
/// session; the pairing link is written to a file only this user can read,
/// and the six digits from the phone are entered with a second command:
///
///   Pocketdive --remote-pair            start, then print the link file path and the code to enter on the iPhone
///   Pocketdive --remote-approve 123456  enter the phone's six digits
///   Pocketdive --remote-stop            end a session that hasn't connected
///
/// The link is a bearer credential for about two minutes. The digits still
/// come only from the phone that opened it.
enum RemotePair {
  static let name = Notification.Name("local.pocketdive.mac.remote")
  /// Tests point this at a scratch folder so they never touch real files.
  nonisolated(unsafe) static var directoryOverride: URL?
  static var directory: URL {
    directoryOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Pocketdive")
  }
  static var file: URL { directory.appendingPathComponent("remote-link") }
  /// The six digits for the iPhone, next to the link. Same folder, same 0600.
  /// Written only in remote mode and removed when the pairing ends. Never traced.
  static var codeFile: URL { directory.appendingPathComponent("remote-code") }

  static func saveCode(_ digits: String) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    clearCode()
    FileManager.default.createFile(atPath: codeFile.path, contents: Data((digits + "\n").utf8),
      attributes: [.posixPermissions: 0o600])
  }

  static func clearCode() { try? FileManager.default.removeItem(at: codeFile) }

  static func save(_ link: String) {
    let dir = directory
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    clear()
    FileManager.default.createFile(atPath: file.path, contents: Data((link + "\n").utf8),
      attributes: [.posixPermissions: 0o600])
  }

  static func clear() { try? FileManager.default.removeItem(at: file) }

  @MainActor static func listen(_ model: Model) {
    DistributedNotificationCenter.default().addObserver(forName: name, object: nil, queue: .main) { note in
      let command = note.object as? String ?? ""
      MainActor.assumeIsolated { handle(command, model) }
    }
  }

  @MainActor static func handle(_ command: String, _ model: Model) {
    if command == "start" {
      guard !model.connected, !model.running, !model.browser else { return }
      // Judge readiness with nothing of the idle listener left over (its view-only fallback).
      model.releaseIdleListener()
      if model.pocket { model.stop() }
      model.ended = false
      model.remote = true
      if !model.testMode { model.refresh() }
      // Voice needs Skydive running. Nobody is at the Mac to open it, so
      // launch it and give it a few seconds before falling back to view only.
      if !model.readyForQR && model.screenOK && !model.skydiveOK && model.driver && !model.testMode,
         let skydive = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.sky.dive") {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: skydive, configuration: config)
        Task { @MainActor in
          for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(500))
            model.refresh()
            if model.skydiveOK { break }
          }
          begin(model)
        }
        return
      }
      begin(model)
    } else if command.hasPrefix("approve "), model.remote {
      approve(String(command.dropFirst(8)), model)
    } else if command == "stop", model.remote, !model.connected {
      model.stop()
      model.startTrustedListener()
    }
  }

  @MainActor private static func begin(_ model: Model) {
    guard model.remote, !model.connected, !model.running, !model.browser else {
      model.startTrustedListener()
      return
    }
    // Nobody is at the Mac to finish voice setup, so fall back to the screen alone.
    if !model.readyForQR && model.screenOK { model.viewOnly = true }
    let status = "screen=\(model.screenOK) skydive=\(model.skydiveOK) mic=\(model.driver) accessibility=\(model.accessOK) viewOnly=\(model.viewOnly)\n"
    if !model.testMode {
      try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try? Data(status.utf8).write(to: directory.appendingPathComponent("remote-status"))
    }
    model.startPocket()
    if model.child == nil { model.remote = false }
  }

  @MainActor private static func approve(_ digits: String, _ model: Model) {
    guard digits.utf8.count == 6, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return }
    model.phoneDigits = digits
    model.approvePhone()
  }

  /// Runs in a second copy of the app launched from a shell. Returns true when
  /// the arguments were a remote command, so that copy exits.
  static func command(_ args: [String]) -> Bool {
    let post = { (c: String) in
      DistributedNotificationCenter.default().postNotificationName(name, object: c, userInfo: nil,
        deliverImmediately: true)
    }
    if args.contains("--remote-pair") {
      clear()
      clearCode()
      post("start")
      for _ in 0..<60 where !FileManager.default.fileExists(atPath: file.path) {
        Thread.sleep(forTimeInterval: 0.5)
      }
      if FileManager.default.fileExists(atPath: file.path) {
        print(file.path)
        // An entry phone asks for the digits the Mac shows. Printed after the link path.
        if let raw = try? String(contentsOf: codeFile, encoding: .utf8) {
          let shown = PairCode.display(raw.trimmingCharacters(in: .whitespacesAndNewlines))
          if !shown.isEmpty { print("Code for your iPhone: " + shown) }
        }
      } else {
        FileHandle.standardError.write(Data("No link yet. Is Pocketdive running with its permissions granted?\n".utf8))
      }
      return true
    }
    if let i = args.firstIndex(of: "--remote-approve"), i + 1 < args.count {
      post("approve " + args[i + 1])
      return true
    }
    if args.contains("--remote-stop") { post("stop"); return true }
    return false
  }
}

@MainActor extension Model {
  // Remote commands come from any local process that can post a distributed
  // notification, so they must do nothing unless this Mac started remote mode.
  func testRemotePair() -> Bool {
    let sample = Model()
    sample.testMode = true
    sample.pocket = true
    sample.verifyingPhone = true
    RemotePair.handle("approve 123456", sample)
    guard sample.phoneDigits.isEmpty else { return false }
    RemotePair.handle("stop", sample)
    guard sample.pocket else { return false }
    sample.remote = true
    for invalid in ["approve 12345", "approve 1234567", "approve a12345", "approve １２３４５６",
                    "approve 123 456", "approve ", "approve123456"] {
      RemotePair.handle(invalid, sample)
      guard sample.phoneDigits.isEmpty else { return false }
    }
    RemotePair.handle("approve 001234", sample)
    guard sample.phoneDigits == "001234" else { return false }
    sample.phoneDigits = ""
    sample.connected = true
    RemotePair.handle("stop", sample)
    guard sample.pocket, sample.remote else { return false }
    return true
  }
}
