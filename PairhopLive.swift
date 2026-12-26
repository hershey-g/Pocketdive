// SPDX-License-Identifier: GPL-3.0-only
import ActivityKit
import Foundation

// One per viewer. Call show() on every change and end() on disconnect.
// The callbacks are held until end(), so capture the viewer weakly.
// onMute must only mute and onEnd must only disconnect.
@MainActor final class PairhopLive {
  private struct Ref { weak var live: PairhopLive? }
  private typealias Content = PairhopActivityAttributes.ContentState

  private static var sessions: [String: Ref] = [:]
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
    Self.sessions[session] = Ref(live: self)
    let next = Content(
      status: Self.generic(status, connecting: connecting),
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

  func end() {
    Self.sessions[session] = nil
    onMute = nil
    onEnd = nil
    heartbeat?.cancel()
    heartbeat = nil
    if let activity {
      Self.enqueue { await activity.end(nil, dismissalPolicy: .immediate) }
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
      // The Mac has yet to confirm the stop. The viewer's next show() says.
      let micStatuses = ["Mic on", "Starting mic", "Waiting for Skydive", "Skydive is listening"]
      if micStatuses.contains(muted.status) { muted.status = "Stopping" }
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
    sessions[session]?.live?.perform(action)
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

  // Only fixed text reaches the Lock Screen, so a host name or an error
  // message passed by mistake is replaced.
  private static func generic(_ status: String, connecting: Bool) -> String {
    let allowed = [
      "Connecting", "Reconnecting", "Connected", "Waiting for approval", "Mic on",
      "Starting mic", "Waiting for Skydive", "Skydive is listening", "Stopping", "Paused",
    ]
    return allowed.first { status.hasPrefix($0) } ?? (connecting ? "Connecting" : "Open Pairhop to check")
  }
}
