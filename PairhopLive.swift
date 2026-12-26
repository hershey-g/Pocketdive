// SPDX-License-Identifier: GPL-3.0-only
import ActivityKit
import Foundation
import UIKit

// MARK: Rules
// Plain Foundation: scripts/test_private_viewer.sh compiles this section by itself.

enum PairhopLiveRules {
  // Every status the two viewers send. Only these reach the Lock Screen, matched
  // whole, so a host name or an error message passed by mistake is replaced.
  static let statuses: Set<String> = [
    // Pairing and connecting.
    "Connecting", "Reconnecting", "Checking the code", "Enter the code from your Mac",
    "Waiting for approval on your Mac",
    // First frame.
    "Waiting for the screen", "Waiting for the first screen",
    // Connected and voice.
    "Connected. Mic on", "Connected. Mic muted", "Starting mic", "Mic on. Waiting for Skydive",
    "Skydive is listening", "Mic muted. Confirming with Skydive", "Stopping",
    // Notices, including the 20 s warning.
    "Check Skydive on your Mac. It may not have heard the change.",
    "Check Skydive on your Mac. It may still be listening.",
    "Allow microphone access for Pairhop in iPhone Settings.",
    "The mic couldn’t start. Tap the mic to try again.", "Microphone unavailable.",
    "The microphone stopped. Tap the mic to try again.",
    "Audio stopped reaching your Mac. Tap the mic to try again.",
  ]

  static func generic(_ status: String, connecting: Bool) -> String {
    statuses.contains(status) ? status : connecting ? "Connecting" : "Open Pairhop to check"
  }

  /// The status to show right after the activity's Mute button.
  static func muted(_ status: String) -> String {
    let talking = [
      "Connected. Mic on", "Starting mic", "Mic on. Waiting for Skydive", "Skydive is listening",
    ]
    // The Mac has yet to confirm the stop. The viewer's next show() says.
    return talking.contains(status) ? "Stopping" : status
  }
}

/// Routes a button press to the session it was drawn for. An ended or released
/// session is not found, so an old button does nothing.
struct LiveSessions<Target: AnyObject> {
  private struct Ref { weak var target: Target? }
  private var refs: [String: Ref] = [:]

  subscript(id: String) -> Target? {
    get { refs[id]?.target }
    set { refs[id] = newValue.map { Ref(target: $0) } }
  }
}

// MARK: End rules

// One per viewer. Call show() on every change and end() on disconnect.
// The callbacks are held until end(), so capture the viewer weakly.
// onMute must only mute and onEnd must only disconnect.
@MainActor final class PairhopLive {
  private typealias Content = PairhopActivityAttributes.ContentState

  private static var sessions = LiveSessions<PairhopLive>()
  // ActivityKit updates and ends are async. One chain keeps them in order.
  private static var queue: Task<Void, Never>?
  // A suspended app can't refresh, so the widget stops claiming a state.
  private static let staleAfter: TimeInterval = 180

  private var session = UUID().uuidString
  private var activity: Activity<PairhopActivityAttributes>?
  private var state: Content?
  private var onMute: (() -> Void)?
  private var onEnd: (() -> Void)?
  private var heartbeat: Task<Void, Never>?

  init() {
    PairhopActivityActions.handle = { action, session in
      await PairhopLive.handle(action, session: session)
    }
  }

  // A viewer released without end() must not leave its activity behind.
  deinit {
    heartbeat?.cancel()
    if let old = activity {
      Task { await old.end(nil, dismissalPolicy: .immediate) }
    }
  }

  // Safe to call repeatedly. If Live Activities are off, or iOS refuses the
  // request, the next call tries again. A dismissed activity stays dismissed.
  func show(_ status: String, connecting: Bool, micOn: Bool,
            onMute: @escaping () -> Void, onEnd: @escaping () -> Void) {
    self.onMute = onMute
    self.onEnd = onEnd
    Self.sessions[session] = self
    let next = Content(
      status: PairhopLiveRules.generic(status, connecting: connecting),
      connectingSince: connecting ? (state?.connectingSince ?? Date()) : nil,
      micOn: micOn)
    let changed = next != state
    state = next
    if activity == nil {
      start()
    } else if changed {
      push()
    }
  }

  // Returns before iOS has removed the activity. A background task asks iOS to
  // keep the app running until it has, for a few seconds at most.
  func end() {
    Self.sessions[session] = nil
    onMute = nil
    onEnd = nil
    heartbeat?.cancel()
    heartbeat = nil
    if let activity {
      let hold = BackgroundHold("PairhopEndActivity")
      Self.enqueue {
        await activity.end(nil, dismissalPolicy: .immediate)
        await MainActor.run { hold.release() }
      }
    }
    activity = nil
    state = nil
    session = UUID().uuidString
  }

  // Removes activities left by an earlier launch. The list is read now, so
  // an activity started after this call is never touched.
  static func cleanup() {
    for old in Activity<PairhopActivityAttributes>.activities {
      enqueue { await old.end(nil, dismissalPolicy: .immediate) }
    }
  }

  private func start() {
    guard let state, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
    do {
      activity = try Activity.request(
        attributes: PairhopActivityAttributes(session: session),
        content: Self.content(state), pushType: nil)
    } catch {
      return
    }
    heartbeat = Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(60))
        guard !Task.isCancelled, let self else { return }
        self.push()
      }
    }
  }

  private func push() {
    guard let activity, let state else { return }
    let content = Self.content(state)
    Self.enqueue { await activity.update(content) }
  }

  private func perform(_ action: PairhopActivityActions.Action) {
    switch action {
    case .mute:
      // Never forward a tap while muted: the viewer's mute may be a toggle.
      guard var muted = state, muted.micOn, let onMute else { return }
      muted.micOn = false
      muted.status = PairhopLiveRules.muted(muted.status)
      state = muted
      push()
      onMute()
    case .end:
      let disconnect = onEnd
      end()
      disconnect?()
    }
  }

  private static func handle(_ action: PairhopActivityActions.Action, session: String) async {
    sessions[session]?.perform(action)
    // Let the update land before iOS suspends the app again.
    await queue?.value
  }

  private static func content(_ state: Content) -> ActivityContent<Content> {
    ActivityContent(state: state, staleDate: Date(timeIntervalSinceNow: staleAfter))
  }

  private static func enqueue(_ work: @escaping () async -> Void) {
    let previous = queue
    queue = Task {
      await previous?.value
      await work()
    }
  }
}

/// One UIKit background task, released once: by the work, by expiry or after 5 seconds.
@MainActor private final class BackgroundHold {
  private var id = UIBackgroundTaskIdentifier.invalid

  init(_ name: String) {
    id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
      MainActor.assumeIsolated { self?.release() }
    }
    // A stalled ActivityKit call must not hold the task, and an expiry callback
    // can't be counted on when this starts inside another task's expiry.
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(5))
      self?.release()
    }
  }

  func release() {
    guard id != .invalid else { return }
    UIApplication.shared.endBackgroundTask(id)
    id = .invalid
  }
}
