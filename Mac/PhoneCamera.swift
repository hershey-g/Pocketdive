// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// A non-activating preview so Skydive can see the phone while other apps have focus.
@MainActor final class PhoneCamera {
  private let view = NSImageView()
  private var window: NSPanel?
  private var portrait = false
  func show(_ data: Data) {
    guard let picture = NSImage(data: data) else { return }
    let vertical = picture.size.height > picture.size.width
    if window == nil {
      let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .utilityWindow, .nonactivatingPanel, .resizable],
                          backing: .buffered, defer: false)
      panel.title = "Pairhop · Phone camera"
      panel.level = .floating
      panel.isFloatingPanel = true
      panel.hidesOnDeactivate = false
      panel.isReleasedWhenClosed = false
      panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      panel.backgroundColor = .black
      panel.isMovableByWindowBackground = true
      view.imageScaling = .scaleProportionallyUpOrDown
      panel.contentView = view
      window = panel
    }
    if let panel = window, !panel.isVisible || vertical != portrait {
      let size = vertical ? NSSize(width: 235, height: 350) : NSSize(width: 380, height: 240)
      panel.setContentSize(size)
      if let frame = NSScreen.main?.visibleFrame, !panel.isVisible {
        panel.setFrameOrigin(.init(x: frame.maxX - size.width - 24, y: frame.minY + 28))
      }
      portrait = vertical
      panel.orderFrontRegardless()
    }
    view.image = picture
  }
  func hide() {
    window?.orderOut(nil)
    view.image = nil
    window = nil
  }
}
