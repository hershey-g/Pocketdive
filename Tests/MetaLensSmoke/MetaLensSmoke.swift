import MWDATCore
import MWDATMockDevice
import SwiftUI
import UIKit

@main
struct LensMockHarness: App {
    @StateObject private var lens = MetaLens()
    @State private var stage = "Starting"
    @State private var mock: (any MockGlasses)?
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
                if let mock { Preview(mock: mock) }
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
            mock = device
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

    private struct Preview: UIViewRepresentable {
        var mock: any MockGlasses
        func makeUIView(context: Context) -> UIView { mock.services.display.createPreviewView() }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}
