// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// Finding and opening ChatGPT and Skydive for a phone that unmuted. Opening never presses a
/// key or a control. Tests replace every reader, so nothing real is launched.
@MainActor struct SkydiveApps {
  enum App { case chatGPT, skydive }
  var url: @MainActor (App) -> URL?
  var running: @MainActor (App) -> Bool
  var hidden: @MainActor (App) -> Bool
  /// False when macOS could not open it.
  var open: @MainActor (App, URL) async -> Bool

  private static func ids(_ app: App) -> [String] {
    app == .skydive ? ["com.openai.sky.dive"] : ["com.openai.codex", "com.openai.chat"]
  }
  private static func processes(_ app: App) -> [NSRunningApplication] {
    ids(app).flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
  }
  private static func installed(_ app: App) -> URL? {
    for id in ids(app) {
      if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
    }
    // Skydive can ship inside ChatGPT without being registered on its own yet.
    guard app == .skydive else { return nil }
    return nested(in: ids(.chatGPT).compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) })
  }
  /// The first ChatGPT bundle that carries Skydive, whichever of the two apps that is.
  static func nested(
    in apps: [URL], exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
  ) -> URL? {
    apps.map { $0.appendingPathComponent("Contents/Resources/Skydive.app") }.first { exists($0.path) }
  }
  static let live = SkydiveApps(
    url: { SkydiveApps.installed($0) },
    running: { !SkydiveApps.processes($0).isEmpty },
    hidden: { SkydiveApps.processes($0).contains { $0.isHidden } },
    open: { app, url in
      for process in SkydiveApps.processes(app) where process.isHidden { process.unhide() }
      let config = NSWorkspace.OpenConfiguration()
      config.activates = false
      do {
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        return true
      } catch { return false }
    })
}
