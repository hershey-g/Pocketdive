// SPDX-License-Identifier: GPL-3.0-only
import AppKit
import SwiftUI

/// A small floating card next to System Settings with this app's icon, so the
/// person can drag Pocketdive straight into the privacy list instead of
/// hunting for it in Applications with the + button.
@MainActor enum DragHint {
  private static var panel: NSPanel?
  private static var place: Task<Void, Never>?

  static func show(_ pane: String, until granted: @escaping @MainActor () -> Bool) {
    hide()
    let card = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 92),
      styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
      backing: .buffered, defer: false)
    card.titleVisibility = .hidden
    card.titlebarAppearsTransparent = true
    card.isMovableByWindowBackground = true
    card.level = .floating
    card.hidesOnDeactivate = false
    card.isReleasedWhenClosed = false
    card.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    card.contentView = NSHostingView(rootView: Card(pane: pane))
    panel = card
    position(card)
    card.orderFrontRegardless()
    // Settings takes a moment to open; follow it briefly, then close the card
    // once access is granted or after two minutes.
    place = Task { @MainActor in
      for tick in 0..<240 {
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled, panel === card else { return }
        if tick < 6 { position(card) }
        if granted() { break }
      }
      if panel === card { hide() }
    }
  }

  static func hide() {
    place?.cancel()
    place = nil
    panel?.close()
    panel = nil
  }

  /// Beside the Settings window when its bounds are known (no Screen Recording
  /// needed for bounds), otherwise near the bottom of the main screen.
  private static func position(_ card: NSPanel) {
    guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
    let size = card.frame.size
    var origin = NSPoint(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 40)
    if let settings = settingsFrame() {
      // CG window bounds use a top-left origin on the primary display.
      let primary = NSScreen.screens.first?.frame.height ?? screen.frame.height
      let bottom = primary - settings.maxY
      var x = settings.maxX + 12
      if x + size.width > screen.visibleFrame.maxX { x = settings.maxX - size.width - 16 }
      origin = NSPoint(x: x, y: max(screen.visibleFrame.minY + 8, bottom + 24))
    }
    card.setFrameOrigin(origin)
  }

  private static func settingsFrame() -> CGRect? {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
    for window in list where (window[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier
      && (window[kCGWindowLayer as String] as? Int) == 0 {
      if let bounds = window[kCGWindowBounds as String] as? NSDictionary,
         let rect = CGRect(dictionaryRepresentation: bounds), rect.width > 300 { return rect }
    }
    return nil
  }

  private struct Card: View {
    let pane: String
    var body: some View {
      HStack(spacing: 12) {
        AppTile().frame(width: 56, height: 56)
        VStack(alignment: .leading, spacing: 3) {
          Text("Drag Pocketdive into the list").font(.system(size: 13, weight: .semibold))
          Text("Drop it on \(pane) in Settings, then turn it on.")
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
      .frame(width: 300)
    }
  }

  /// The icon is a real file drag of this copy of the app, which the privacy
  /// lists in System Settings accept.
  private struct AppTile: NSViewRepresentable {
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ view: Source, context: Context) {}

    final class Source: NSImageView, NSDraggingSource {
      override init(frame: NSRect) {
        super.init(frame: frame)
        image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityLabel("Pocketdive app. Drag into System Settings.")
      }
      required init?(coder: NSCoder) { nil }
      override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
      override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
      }
      func draggingSession(_ session: NSDraggingSession,
                           sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
      }
    }
  }
}
