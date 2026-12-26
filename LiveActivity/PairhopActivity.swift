// SPDX-License-Identifier: GPL-3.0-only
// Compiled into both the app and the widget extension.
import ActivityKit
import AppIntents
import Foundation

// Everything here can show on a locked screen. Keep names, addresses and
// pairing data out. `session` is a random ID made just for one activity.
struct PairhopActivityAttributes: ActivityAttributes {
  struct ContentState: Codable, Hashable {
    var status: String
    var connectingSince: Date?
    var micOn: Bool
  }
  var session: String
}

// LiveActivityIntent runs in the app's process. The app installs the handler.
// With no handler, or an ID that is no longer live, a tap does nothing.
@MainActor enum PairhopActivityActions {
  enum Action { case mute, end }
  static var handle: ((Action, String) async -> Void)?
}

struct PairhopMuteIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "Mute Pairhop mic"
  static var isDiscoverable: Bool { false }

  @Parameter(title: "Session") var session: String

  init() {}
  init(session: String) { self.session = session }

  @MainActor func perform() async throws -> some IntentResult {
    await PairhopActivityActions.handle?(.mute, session)
    return .result()
  }
}

struct PairhopEndIntent: LiveActivityIntent {
  static let title: LocalizedStringResource = "End Pairhop session"
  static var isDiscoverable: Bool { false }

  @Parameter(title: "Session") var session: String

  init() {}
  init(session: String) { self.session = session }

  @MainActor func perform() async throws -> some IntentResult {
    await PairhopActivityActions.handle?(.end, session)
    return .result()
  }
}
