// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreImage
import UIKit

/// Shoots the phone camera as small JPEGs for the Mac's floating camera
/// window. Same limits as the web app: about 9 frames a second, at most 840 px
/// on the long side (640 while the mic is on), and 360 KB a frame.
final class MenuCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
  enum Failure: Error {
    case denied, unavailable

    var message: String {
      switch self {
      case .denied: "Allow camera access for Pocketdive in iPhone Settings."
      case .unavailable: "No camera here. Try this on your iPhone."
      }
    }
  }

  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "ai.pocketdive.camera")
  private let output = AVCaptureVideoDataOutput()
  private let context = CIContext()
  private var lastFrame = ContinuousClock.now
  private var inFlight = false
  private var long: CGFloat = 840
  private(set) var position = AVCaptureDevice.Position.back
  /// Called on a background queue with base64 JPEG bytes. Call `done` when the
  /// frame has been handled so the next one can be taken.
  var onFrame: ((String, @escaping () -> Void) -> Void)?
  var onStopped: (() -> Void)?

  override init() {
    super.init()
    NotificationCenter.default.addObserver(
      self, selector: #selector(interrupted), name: AVCaptureSession.runtimeErrorNotification,
      object: session)
    NotificationCenter.default.addObserver(
      self, selector: #selector(interrupted), name: AVCaptureSession.wasInterruptedNotification,
      object: session)
  }

  deinit { NotificationCenter.default.removeObserver(self) }

  @objc private func interrupted() {
    stop()
    onStopped?()
  }

  /// Smaller frames while the microphone shares the uplink.
  func setMicOn(_ on: Bool) { queue.async { self.long = on ? 640 : 840 } }

  func start(position: AVCaptureDevice.Position = .back) async throws {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: break
    case .notDetermined:
      guard await AVCaptureDevice.requestAccess(for: .video) else { throw Failure.denied }
    default: throw Failure.denied
    }
    guard
      let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        ?? AVCaptureDevice.default(for: .video),
      let input = try? AVCaptureDeviceInput(device: device)
    else { throw Failure.unavailable }
    try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
      queue.async {
        self.session.beginConfiguration()
        self.session.inputs.forEach(self.session.removeInput)
        self.session.sessionPreset = .vga640x480
        guard self.session.canAddInput(input) else {
          self.session.commitConfiguration()
          return done.resume(throwing: Failure.unavailable)
        }
        self.session.addInput(input)
        if !self.session.outputs.contains(self.output) {
          self.output.alwaysDiscardsLateVideoFrames = true
          self.output.setSampleBufferDelegate(self, queue: self.queue)
          if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
        }
        // Frames arrive upright for a portrait phone.
        if let connection = self.output.connection(with: .video),
          connection.isVideoRotationAngleSupported(90)
        {
          connection.videoRotationAngle = 90
        }
        self.session.commitConfiguration()
        self.position = device.position
        self.inFlight = false
        if !self.session.isRunning { self.session.startRunning() }
        done.resume()
      }
    }
  }

  func stop() {
    queue.async {
      if self.session.isRunning { self.session.stopRunning() }
      self.session.beginConfiguration()
      self.session.inputs.forEach(self.session.removeInput)
      self.session.commitConfiguration()
      self.inFlight = false
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    guard !inFlight, lastFrame.duration(to: .now) > .milliseconds(115),
      let pixels = CMSampleBufferGetImageBuffer(buffer)
    else { return }
    var image = CIImage(cvPixelBuffer: pixels)
    let scale = min(1, long / max(image.extent.width, image.extent.height))
    if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) }
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let jpeg = context.jpegRepresentation(
        of: image, colorSpace: space,
        options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.69]),
      jpeg.count <= 360 * 1024
    else { return }
    lastFrame = .now
    inFlight = true
    onFrame?(jpeg.base64EncodedString()) { [weak self] in
      self?.queue.async { self?.inFlight = false }
    }
  }
}
