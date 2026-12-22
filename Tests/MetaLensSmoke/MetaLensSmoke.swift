import MWDATCore
import MWDATMockDevice
import SwiftUI
import UIKit

@main
struct LensMockHarness: App {
    @StateObject private var lens = MetaLens()
    @State private var stage = "Starting"
    @State private var preview: UIView?
    private let setupFailure: String?

    init() {
        do throws(WearablesError) {
            try Wearables.configure()
            setupFailure = nil
        } catch {
            let issue = "Wearables.configure: \(error.rawValue) \(error.description)"
            setupFailure = issue
            NSLog("META TEST CONFIG FAIL %@", issue)
        }
    }

    var body: some Scene {
        WindowGroup {
            VStack {
                SwiftUI.Text(stage)
                SwiftUI.Text(lens.status)
                if let preview { Preview(view: preview) }
            }
            .task { await run() }
        }
    }

    @MainActor private func run() async {
        guard stage == "Starting" else { return }
        if let setupFailure {
            stage = "FAIL \(setupFailure)"
            return
        }
        do {
            MockDeviceKit.shared.enable()
            let device = try MockDeviceKit.shared.pairGlasses(model: .metaRayBanDisplay)
            preview = device.services.display.createPreviewView()
            device.unfold()
            device.powerOn()
            device.don()

            lens.connect()
            try await check("Connect") { lens.active && lens.status == "Glasses ready" }
            try show(.systemBlue, label: "Snapshot one")
            try await check("First image sent") { lens.status == "Snapshot sent" }
            try await Task.sleep(for: .seconds(3))
            try show(.systemGreen, label: "Snapshot two")
            try await check("Refresh sent") { lens.status == "Snapshot sent" }
            try await check("Snapshot cleared after expiry", timeout: .seconds(20)) {
                lens.active && lens.status == "Snapshot expired"
            }
            try show(.systemPurple, label: "Snapshot three")
            try await check("Third image sent") { lens.status == "Snapshot sent" }
            lens.clear()
            try await check("Explicit clear") { lens.active && lens.status == "Glasses ready" }
            try show(.systemRed, label: "Snapshot four")
            guard !lens.show(sample(.systemOrange, label: "Unexpected snapshot")) else {
                throw Failure(status: "Two snapshots were accepted at once")
            }
            lens.stop()
            try await check("Disconnected") { !lens.active && lens.status == "Glasses disconnected" }
            try await Task.sleep(for: .seconds(3))
            guard lens.status == "Glasses disconnected" else { throw Failure(status: lens.status) }

            lens.connect()
            try await check("Reconnect") { lens.active && lens.status == "Glasses ready" }
            try await runLive(on: device)
            try await runTransportChecks()
            lens.stop()
            stage = "PASS"
            NSLog("META TEST PASS")
        } catch {
            lens.stop()
            stage = "FAIL \(error)"
            NSLog("META TEST FAIL %@", String(describing: error))
        }
    }

    private struct Failure: Error { var status: String }

    @MainActor private func runLive(on device: any MockGlasses) async throws {
        let desktop = try startLive()
        try await check("Live image sent") { lens.liveFrameCount > 0 }
        guard !lens.show(sample(.systemOrange, label: "Unexpected snapshot")) else {
            throw Failure(status: "Snapshot accepted during Live")
        }

        let clock = ContinuousClock()
        let start = clock.now
        let initialCount = lens.liveFrameCount
        var previewImages = Set<Data>()
        for _ in 0..<10 {
            try await clock.sleep(for: .seconds(1))
            guard lens.live && lens.active else { throw Failure(status: "Live ended: \(lens.status)") }
            if let image = previewImage() { previewImages.insert(image) }
        }
        let elapsed = start.duration(to: clock.now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let completed = lens.liveFrameCount - initialCount
        let fps = Double(completed) / seconds
        NSLog("META TEST Live: %d completed in %.2f s (%.2f fps average, %.2f fps reported)",
              completed, seconds, fps, lens.liveFPS)
        guard (4...9).contains(fps), lens.liveFPS > 0 else {
            throw Failure(status: "Live completion rate \(fps) fps")
        }
        guard previewImages.count >= 3 else {
            throw Failure(status: "Preview did not show changing Live frames (\(previewImages.count) samples)")
        }
        NSLog("META TEST Preview showed %d distinct Live frames", previewImages.count)

        lens.stopLive()
        try await check("Live stopped and cleared", timeout: .seconds(5)) {
            !lens.live && lens.active && lens.status == "Glasses ready"
        }
        try await staysStopped(desktop)

        let stallingDesktop = try startLive(MovingDesktop(interval: .milliseconds(2_500)))
        try await check("Live kept running with slow desktop frames", timeout: .seconds(7)) {
            lens.live && lens.active && lens.liveFrameCount >= 3
        }
        stallingDesktop.produceFrames = false
        try await check("Stale frame cleared while waiting", timeout: .seconds(5)) {
            lens.live && lens.active && lens.status == "Waiting for desktop frames"
        }
        try await check("Stale source timed out", timeout: .seconds(10)) {
            !lens.live && lens.active && lens.status == "Desktop frames stopped"
        }
        stallingDesktop.produceFrames = true
        try await staysStopped(stallingDesktop)

        let disconnectedDesktop = try startLive()
        try await check("Live before disconnect") { lens.liveFrameCount >= 2 }
        device.powerOff()
        try await check("Mock disconnect ended Live") { !lens.live && !lens.active }
        try await staysStopped(disconnectedDesktop)

        device.powerOn()
        device.don()
        lens.connect()
        try await check("Reconnect after Live disconnect") { lens.active && lens.status == "Glasses ready" }
        try await staysStopped(disconnectedDesktop)
        _ = try startLive()
        try await check("Explicit Live restart after reconnect") { lens.liveFrameCount >= 2 }
        lens.stopLive()
        try await check("Restarted Live cleared", timeout: .seconds(5)) {
            !lens.live && lens.active && lens.status == "Glasses ready"
        }
    }

    @MainActor private func runTransportChecks() async throws {
        let gate = SendGate()
        defer {
            lens.sendLiveForTesting = nil
            gate.release()
        }

        lens.sendLiveForTesting = { _, send in
            await gate.hold()
            try await send()
        }
        let desktop = try startLive()
        try await check("Send held by transport") { gate.isHeld }
        try await Task.sleep(for: .milliseconds(2_200))
        guard lens.live && lens.active && lens.liveFrameCount == 0 else {
            throw Failure(status: "Live send ended or counted before completion: \(lens.status)")
        }
        lens.sendLiveForTesting = nil
        gate.release()
        try await check("Delayed SDK send completed") { lens.liveFrameCount > 0 }

        lens.sendLiveForTesting = { _, send in
            await gate.hold()
            try await send()
        }
        try await check("Send pending before Stop live") { gate.isHeld }
        let countBeforeStop = lens.liveFrameCount
        lens.stopLive()
        guard !lens.live && lens.liveFPS == 0 else {
            throw Failure(status: "Stop did not end Live while a send was pending")
        }
        lens.sendLiveForTesting = nil
        gate.release()
        try await check("Pending send settled and Live cleared") {
            lens.active && lens.status == "Glasses ready"
        }
        try await staysStopped(desktop)
        guard lens.liveFrameCount == countBeforeStop else {
            throw Failure(status: "Pending send counted after Stop live")
        }

        lens.sendLiveForTesting = { _, send in
            await gate.hold()
            try await send()
        }
        let blockedDesktop = try startLive()
        try await check("Transport blocked again") { gate.isHeld }
        try await check("Transport timeout disconnected", timeout: .seconds(6)) {
            !lens.live && !lens.active && lens.status == "Glasses stopped responding. Tap Connect to retry."
        }
        lens.connect()
        try await check("Reconnect after send timeout") { lens.active && lens.status == "Glasses ready" }
        gate.release()
        try await staysStopped(blockedDesktop)
        guard lens.active && lens.status == "Glasses ready" && lens.liveFrameCount == 0 else {
            throw Failure(status: "Old SDK send changed the reconnected session")
        }

        lens.sendLiveForTesting = { _, _ in throw Failure(status: "Injected transport failure") }
        let failedDesktop = try startLive()
        try await check("Failed send disconnected") {
            !lens.live && !lens.active && lens.status == "Live view failed. Tap Connect to retry."
        }
        try await staysStopped(failedDesktop)
    }

    @MainActor private func startLive(_ desktop: MovingDesktop? = nil) throws -> MovingDesktop {
        let desktop = desktop ?? MovingDesktop()
        guard lens.startLive({ desktop.next() }), lens.liveFrameCount == 0 else {
            throw Failure(status: "Live did not start with a fresh count: \(lens.status)")
        }
        return desktop
    }

    @MainActor private func staysStopped(_ desktop: MovingDesktop) async throws {
        let requests = desktop.requests
        let completed = lens.liveFrameCount
        try await Task.sleep(for: .milliseconds(500))
        guard !lens.live, lens.liveFPS == 0, lens.liveFrameCount == completed, desktop.requests == requests else {
            throw Failure(status: "Live continued or restarted: \(lens.status)")
        }
    }

    @MainActor private func previewImage() -> Data? {
        guard let preview, preview.window != nil, !preview.bounds.isEmpty else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.cgContext.scaleBy(x: size.width / preview.bounds.width, y: size.height / preview.bounds.height)
            preview.drawHierarchy(in: preview.bounds, afterScreenUpdates: false)
        }
        return image.pngData()
    }

    @MainActor private func check(_ name: String, timeout: Duration = .seconds(12), _ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try await clock.sleep(for: .milliseconds(100))
        }
        guard condition() else { throw Failure(status: "\(name): \(lens.status)") }
        stage = name
        NSLog("META TEST %@", name)
    }

    private func show(_ color: UIColor, label: String) throws {
        guard lens.show(sample(color, label: label)) else {
            throw Failure(status: "Snapshot was declined: \(lens.status)")
        }
    }

    private func sample(_ color: UIColor, label: String) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 480, height: 256)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 480, height: 256))
            label.draw(at: CGPoint(x: 25, y: 100), withAttributes: [
                .foregroundColor: UIColor.white,
                .font: UIFont.boldSystemFont(ofSize: 38),
            ])
        }
    }

    @MainActor private final class MovingDesktop {
        private let clock = ContinuousClock()
        private let interval: Duration
        private let renderer: UIGraphicsImageRenderer
        private var nextFrameAt: ContinuousClock.Instant
        private var number = 0
        private(set) var requests = 0
        var produceFrames = true

        init(interval: Duration = .milliseconds(62)) {
            self.interval = interval
            nextFrameAt = clock.now
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            renderer = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 256), format: format)
        }

        func next() -> UIImage? {
            requests += 1
            let now = clock.now
            guard produceFrames, now >= nextFrameAt else { return nil }
            nextFrameAt = now.advanced(by: interval)
            number += 1

            return renderer.image { context in
                UIColor(red: 0.08, green: 0.18, blue: 0.28, alpha: 1).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 480, height: 256))
                let windowX = 24 + CGFloat((number * 11) % 242)
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: windowX, y: 60, width: 190, height: 118))
                UIColor.white.setFill()
                context.fill(CGRect(x: windowX, y: 60, width: 190, height: 20))
                "Desktop \(number)".draw(at: CGPoint(x: 24, y: 194), withAttributes: [
                    .foregroundColor: UIColor.white,
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 36, weight: .bold),
                ])
            }
        }
    }

    @MainActor private final class SendGate {
        private var continuation: CheckedContinuation<Void, Never>?
        var isHeld: Bool { continuation != nil }

        func hold() async {
            await withCheckedContinuation { continuation = $0 }
        }

        func release() {
            let pending = continuation
            continuation = nil
            pending?.resume()
        }
    }

    private struct Preview: UIViewRepresentable {
        let view: UIView
        func makeUIView(context: Context) -> UIView { view }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}
