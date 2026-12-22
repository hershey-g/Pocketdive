// SPDX-License-Identifier: GPL-3.0-only
import AppKit

/// Shows only the viewing mode, with no device name, address, or session data.
@MainActor final class GlassesStatus {
  enum Mode: String {
    case aura, meta

    var title: String {
      switch self {
      case .aura: return "Viewing via XREAL glasses"
      case .meta: return "Meta glasses mode active"
      }
    }
  }

  private var panels: [NSNumber: NSPanel] = [:]
  private let size = NSSize(width: 212, height: 32)
  private var mode: Mode?

  func update(mode: Mode?) {
    if mode != self.mode {
      for panel in panels.values { panel.orderOut(nil) }
      panels.removeAll()
      self.mode = mode
    }
    guard let mode else { return }
    var current: [NSNumber: NSPanel] = [:]
    for screen in NSScreen.screens {
      guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
      let area = screen.visibleFrame
      let frame = NSRect(
        x: area.maxX - size.width - 14, y: area.maxY - size.height - 10,
        width: size.width, height: size.height)
      if let panel = panels.removeValue(forKey: id) {
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        current[id] = panel
      } else {
        let panel = makePanel(frame: frame, title: mode.title)
        panel.orderFrontRegardless()
        current[id] = panel
      }
    }
    for panel in panels.values { panel.orderOut(nil) }
    panels = current
  }

  private func makePanel(frame: NSRect, title text: String) -> NSPanel {
    let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.level = .floating
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.isExcludedFromWindowsMenu = true

    let view = NSView()
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor(srgbRed: 0.08, green: 0.13, blue: 0.17, alpha: 1).cgColor
    view.layer?.borderColor = NSColor(srgbRed: 0.37, green: 0.65, blue: 0.60, alpha: 1).cgColor
    view.layer?.borderWidth = 1
    view.layer?.cornerRadius = 10
    panel.contentView = view

    let title = NSTextField(labelWithString: text)
    title.font = .systemFont(ofSize: 15, weight: .semibold)
    title.textColor = NSColor(srgbRed: 0.83, green: 1, blue: 0.96, alpha: 1)
    title.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(title)
    NSLayoutConstraint.activate([
      title.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      title.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
    return panel
  }
}
