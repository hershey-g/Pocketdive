import Combine
import MWDATCore
import MWDATDisplay
import UIKit

@MainActor
final class MetaLens: ObservableObject {
    @Published private(set) var status = "Glasses disconnected"
    @Published private(set) var active = false {
        didSet { refreshCanPresent() }
    }
    @Published private(set) var canPresent = false
    @Published private(set) var live = false
    @Published private(set) var liveFPS: Double = 0
    private(set) var liveFrameCount = 0

    private static let liveInterval: Duration = .milliseconds(125)
    private static let blankAfter: Duration = .seconds(2)
    private static let stopAfter: Duration = .seconds(8)
    private static let liveSendTimeout: Duration = .seconds(3)

    #if DEBUG
    var sendLiveForTesting: (@MainActor (UIImage, @MainActor () async throws -> Void) async throws -> Void)?
    #endif

    private static var configuredWearables: (any WearablesInterface)?

    private var session: DeviceSession?
    private var display: Display?
    private var displayListener: (any AnyListenerToken)?
    private var connection: Task<Void, Never>?
    private var sessionMonitor: Task<Void, Never>?
    private var sessionErrors: Task<Void, Never>?
    private var registration: Task<Void, Never>?
    private var callback: Task<Void, Never>?
    private var transfer: Task<Void, Never>? {
        didSet { refreshCanPresent() }
    }
    private var expiry: Task<Void, Never>?
    private var liveTransfer: Task<Void, Never>? {
        didSet { refreshCanPresent() }
    }
    private var hasContent = false
    private var clearing = false

    func connect() {
        guard !active, connection == nil, registration == nil, callback == nil else { return }

        do {
            let wearables = try sdk()
            switch wearables.registrationState {
            case .available:
                beginRegistration(wearables)
            case .registering:
                status = "Finish connecting in Meta AI"
            case .unavailable:
                status = "Set up your glasses in Meta AI first"
            case .registered:
                status = "Looking for Meta Ray-Ban Display"
                connection = Task { [weak self] in
                    await self?.openDisplay(wearables)
                }
            }
        } catch {
            status = "Glasses setup failed"
        }
    }

    func handleURL(_ url: URL) {
        guard callback == nil,
              let configuration = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any],
              let appLink = configuration["AppLinkURLScheme"] as? String,
              let scheme = URLComponents(string: appLink)?.scheme,
              url.scheme?.caseInsensitiveCompare(scheme) == .orderedSame,
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .contains(where: { $0.name == "metaWearablesAction" }) == true else { return }

        callback = Task { [weak self] in
            guard let self else { return }
            defer { callback = nil }
            do {
                let wearables = try sdk()
                guard try await wearables.handleUrl(url), session == nil else { return }
                status = wearables.registrationState == .registered
                    ? "Glasses authorized. Tap Connect to continue."
                    : "Finish connecting in Meta AI"
            } catch {
                if session == nil { status = "Glasses authorization failed. Tap Connect to retry." }
            }
        }
    }

    @discardableResult
    func show(_ image: UIImage) -> Bool {
        guard canPresent, let display, display.state == .started else { return false }

        expiry?.cancel()
        let capturedAt = Date().formatted(date: .omitted, time: .standard)
        status = "Sending snapshot"
        transfer = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await display.send(FlexBox(spacing: 2) {
                    MWDATDisplay.Text("Snapshot · \(capturedAt)", style: .meta)
                    MWDATDisplay.Image(image: image).flexShrink(1)
                })
                guard let self, !Task.isCancelled else { return }
                transfer = nil
                hasContent = true
                status = "Snapshot sent"
            } catch {
                guard let self, !Task.isCancelled else { return }
                disconnect("Snapshot failed. Reconnect glasses to retry.")
            }
        }
        // Bound the lifetime from the tap, including time spent in the SDK send.
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.clearContent(status: "Snapshot expired", snapshot: true)
        }
        return true
    }

    @discardableResult
    func startLive(_ next: @escaping @MainActor () -> UIImage?) -> Bool {
        guard canPresent, session?.state == .started,
              let display, display.state == .started else { return false }

        expiry?.cancel()
        expiry = nil
        liveFrameCount = 0
        liveTransfer = Task { [weak self] in
            let clock = ContinuousClock()
            // Remove a preceding snapshot before waiting for a new desktop frame.
            if self?.hasContent == true, await self?.clearLiveContent(on: display) != true { return }

            var lastFrame = clock.now
            var measuredAt = lastFrame
            var measuredCount = 0
            var waitingForFrames = false

            while !Task.isCancelled {
                let now = clock.now
                guard let self else { return }
                guard live else { break }
                guard session?.state == .started, display.state == .started else {
                    disconnect("Glasses disconnected")
                    return
                }

                // Pull at most one frame once the previous send has completed.
                if let frame = next() {
                    guard live, !Task.isCancelled else { break }
                    lastFrame = now
                    guard await sendLiveFrame(frame, to: display) else { return }
                    if live, waitingForFrames {
                        waitingForFrames = false
                        status = "Showing desktop live"
                    }
                } else if now - lastFrame >= Self.stopAfter {
                    finishLive(status: "Desktop frames stopped")
                    return
                } else if now - lastFrame >= Self.blankAfter, !waitingForFrames {
                    waitingForFrames = true
                    status = "Waiting for desktop frames"
                    if hasContent, !(await clearLiveContent(on: display)) { return }
                }

                let sampleTime = clock.now
                let elapsed = sampleTime - measuredAt
                if live, elapsed >= .seconds(1) {
                    let components = elapsed.components
                    let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
                    liveFPS = Double(liveFrameCount - measuredCount) / seconds
                    measuredAt = sampleTime
                    measuredCount = liveFrameCount
                }

                guard live else { break }
                do {
                    try await clock.sleep(until: now.advanced(by: Self.liveInterval))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self?.finishLive(status: "Glasses ready")
        }
        status = "Showing desktop live"
        live = true
        return true
    }

    func stopLive() {
        guard live else { return }
        // Let an in-flight SDK send finish before clearing the lens.
        live = false
        liveFPS = 0
        status = "Clearing live view"
    }

    func clear() {
        if liveTransfer != nil {
            stopLive()
        } else {
            clearContent(status: "Glasses ready", snapshot: true)
        }
    }

    func stop() {
        disconnect("Glasses disconnected")
    }

    private func sdk() throws(WearablesError) -> any WearablesInterface {
        if let wearables = Self.configuredWearables { return wearables }

        do throws(WearablesError) {
            try Wearables.configure()
        } catch {
            guard error == .alreadyConfigured else { throw error }
        }
        let wearables = Wearables.shared
        Self.configuredWearables = wearables
        return wearables
    }

    private func beginRegistration(_ wearables: any WearablesInterface) {
        status = "Finish connecting in Meta AI"
        // Meta AI takes the app to the background. Finishing authorization never
        // starts a Display session or sends content.
        registration = Task { [weak self] in
            do {
                try await wearables.startRegistration()
            } catch {
                if self?.session == nil, self?.callback == nil {
                    self?.status = "Couldn’t open Meta AI. Tap Connect to retry."
                }
            }
            self?.registration = nil
        }
    }

    private func openDisplay(_ wearables: any WearablesInterface) async {
        do {
            let selector = AutoDeviceSelector(wearables: wearables, filter: { $0.supportsDisplay() })
            guard try await wait(.seconds(5), until: { selector.activeDevice != nil }) else {
                disconnect("No eligible Meta Ray-Ban Display found")
                return
            }

            let newSession = try wearables.createSession(deviceSelector: selector)
            session = newSession
            observeSession(newSession)
            try newSession.start()
            guard try await wait(.seconds(8), until: { newSession.state == .started }) else {
                disconnect("Glasses connection timed out")
                return
            }

            let newDisplay = try newSession.addDisplay()
            display = newDisplay
            displayListener = newDisplay.statePublisher.listen { [weak self, weak newDisplay] state in
                guard state == .stopping || state == .stopped else { return }
                Task { @MainActor in
                    guard let self, let newDisplay, self.display === newDisplay, self.active else { return }
                    self.disconnect("Glasses disconnected")
                }
            }
            newDisplay.start()
            guard try await wait(.seconds(8), until: { newDisplay.state == .started }) else {
                disconnect("Glasses display timed out")
                return
            }

            connection = nil
            active = true
            status = "Glasses ready"
        } catch is CancellationError {
            // The caller already closed the session.
        } catch let error as DeviceSessionError {
            disconnect(sessionMessage(error))
        } catch {
            disconnect("Couldn’t connect glasses")
        }
    }

    private func observeSession(_ current: DeviceSession) {
        let states = current.stateStream()
        sessionMonitor = Task { [weak self] in
            for await state in states {
                guard let self, !Task.isCancelled, session === current else { return }
                if state == .paused || state == .stopping || state == .stopped {
                    self.disconnect("Glasses disconnected")
                    return
                }
            }
            guard let self, !Task.isCancelled, session === current else { return }
            disconnect("Glasses disconnected")
        }

        let errors = current.errorStream()
        sessionErrors = Task { [weak self] in
            for await error in errors {
                guard let self, !Task.isCancelled, session === current else { return }
                disconnect(sessionMessage(error))
                return
            }
        }
    }

    private func sessionMessage(_ error: DeviceSessionError) -> String {
        switch error {
        case .datAppOnTheGlassesUpdateRequired:
            "Update the glasses app in Meta AI"
        case .deviceNotWorn:
            "Put on your glasses and reconnect"
        case .notRegistered:
            "Authorize your glasses in Meta AI"
        default:
            "Couldn’t connect glasses"
        }
    }

    private func refreshCanPresent() {
        let ready = active && transfer == nil && liveTransfer == nil
        if canPresent != ready { canPresent = ready }
    }

    private func sendLiveFrame(_ image: UIImage, to display: Display) async -> Bool {
        await performLiveTransfer(
            timeout: Self.liveSendTimeout,
            onTimeout: "Glasses stopped responding. Tap Connect to retry.",
            onError: "Live view failed. Tap Connect to retry."
        ) {
            let send: @MainActor () async throws -> Void = {
                guard self.live, !Task.isCancelled, self.display === display,
                      self.session?.state == .started, display.state == .started else { return }
                try await display.send(FlexBox {
                    MWDATDisplay.Image(image: image).flexShrink(1)
                })
                guard !Task.isCancelled else { return }
                self.hasContent = true
                if self.live { self.liveFrameCount += 1 }
            }
            #if DEBUG
            if let sendLiveForTesting {
                try await sendLiveForTesting(image, send)
                return
            }
            #endif
            try await send()
        }
    }

    private func clearLiveContent(on display: Display) async -> Bool {
        let failure = "Glasses disconnected while clearing live view"
        let cleared = await performLiveTransfer(timeout: Self.blankAfter, onTimeout: failure, onError: failure) {
            try await display.clearDisplay()
        }
        if cleared { hasContent = false }
        return cleared
    }

    private func performLiveTransfer(
        timeout: Duration,
        onTimeout: String,
        onError: String,
        _ operation: () async throws -> Void
    ) async -> Bool {
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            self?.disconnect(onTimeout)
        }

        do {
            try await operation()
            guard !Task.isCancelled else { return false }
            expiry?.cancel()
            expiry = nil
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            disconnect(onError)
            return false
        }
    }

    private func finishLive(status message: String) {
        live = false
        liveFPS = 0
        status = message
        clearContent(status: message, snapshot: false)
        liveTransfer = nil
    }

    private func clearContent(status message: String, snapshot: Bool) {
        guard active, let display, !clearing else { return }
        // The SDK can have a send in flight after cancellation. Detach that
        // Display so its result cannot be presented by the next session.
        guard transfer == nil else {
            disconnect(message + ". Tap Connect to continue.")
            return
        }
        guard hasContent else { return }

        expiry?.cancel()
        clearing = true
        status = snapshot ? "Clearing snapshot" : "Clearing live view"
        let failure = snapshot ? "Glasses disconnected while clearing snapshot" : "Glasses disconnected while clearing live view"
        transfer = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await display.clearDisplay()
                guard let self, !Task.isCancelled else { return }
                transfer = nil
                expiry?.cancel()
                expiry = nil
                hasContent = false
                clearing = false
                status = message
            } catch {
                guard let self, !Task.isCancelled else { return }
                disconnect(failure)
            }
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: snapshot ? .seconds(3) : Self.blankAfter) } catch { return }
            self?.disconnect(failure)
        }
    }

    private func disconnect(_ message: String) {
        active = false
        connection?.cancel()
        connection = nil
        sessionMonitor?.cancel()
        sessionMonitor = nil
        sessionErrors?.cancel()
        sessionErrors = nil
        transfer?.cancel()
        transfer = nil
        liveTransfer?.cancel()
        liveTransfer = nil
        expiry?.cancel()
        expiry = nil
        hasContent = false
        clearing = false
        live = false
        liveFPS = 0

        displayListener = nil
        display?.stop()
        display = nil
        session?.stop()
        session = nil
        status = message
    }

    private func wait(_ duration: Duration, until ready: () -> Bool) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: duration)
        while !ready(), clock.now < deadline {
            try await clock.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        return ready()
    }
}
