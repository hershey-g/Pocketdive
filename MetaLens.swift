import Combine
import MWDATCore
import MWDATDisplay
import UIKit

@MainActor
final class MetaLens: ObservableObject {
    @Published private(set) var status = "Glasses disconnected"
    @Published private(set) var active = false

    private static var configuredWearables: (any WearablesInterface)?

    private var session: DeviceSession?
    private var display: Display?
    private var displayListener: (any AnyListenerToken)?
    private var connection: Task<Void, Never>?
    private var sessionMonitor: Task<Void, Never>?
    private var sessionErrors: Task<Void, Never>?
    private var registration: Task<Void, Never>?
    private var callback: Task<Void, Never>?
    private var transfer: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var hasSnapshot = false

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
        guard active, let display, display.state == .started, transfer == nil else { return false }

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
                hasSnapshot = true
                status = "Snapshot sent"
            } catch {
                guard let self, !Task.isCancelled else { return }
                disconnect("Snapshot failed. Reconnect glasses to retry.")
            }
        }
        // Bound the lifetime from the tap, including time spent in the SDK send.
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.clearSnapshot(status: "Snapshot expired")
        }
        return true
    }

    func clear() {
        clearSnapshot(status: "Glasses ready")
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

    private func clearSnapshot(status message: String) {
        guard active, let display else { return }
        // The SDK can have a send in flight after cancellation. Detach that
        // Display so its result cannot be presented by the next session.
        guard transfer == nil else {
            disconnect(message + ". Tap Connect to continue.")
            return
        }
        guard hasSnapshot else { return }

        expiry?.cancel()
        status = "Clearing snapshot"
        transfer = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await display.clearDisplay()
                guard let self, !Task.isCancelled else { return }
                transfer = nil
                expiry?.cancel()
                expiry = nil
                hasSnapshot = false
                status = message
            } catch {
                guard let self, !Task.isCancelled else { return }
                disconnect("Glasses disconnected while clearing snapshot")
            }
        }
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.disconnect("Glasses disconnected while clearing snapshot")
        }
    }

    private func disconnect(_ message: String) {
        connection?.cancel()
        connection = nil
        sessionMonitor?.cancel()
        sessionMonitor = nil
        sessionErrors?.cancel()
        sessionErrors = nil
        transfer?.cancel()
        transfer = nil
        expiry?.cancel()
        expiry = nil
        hasSnapshot = false

        displayListener = nil
        display?.stop()
        display = nil
        session?.stop()
        session = nil
        active = false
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
