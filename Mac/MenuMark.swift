// SPDX-License-Identifier: GPL-3.0-only
import AppKit

// The parachute and phone from the Pairhop icon, cut for a 1× or 2×
// menu bar. AppKit supplies the right contrast for the current wallpaper.
@MainActor enum MenuMark {
  static func image(status: String? = nil) -> NSImage {
    let badge = status.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    // Keep the status item anchor in place when the sharing badge appears.
    let size = NSSize(width: 36, height: 18)
    let image = NSImage(size: size, flipped: true) { _ in
      NSGraphicsContext.saveGraphicsState()
      let center = NSAffineTransform()
      if badge == nil {
        center.translateX(by: (size.width - 19) / 2, yBy: 0)
        center.concat()
      }
      NSColor.black.set()
      let canopy = NSBezierPath()
      canopy.move(to: .init(x: 0.5, y: 9.5))
      canopy.curve(to: .init(x: 18.5, y: 9.5), controlPoint1: .init(x: 0.75, y: -2.5),
                   controlPoint2: .init(x: 18.25, y: -2.5))
      canopy.line(to: .init(x: 15, y: 8))
      canopy.curve(to: .init(x: 9.5, y: 0.75), controlPoint1: .init(x: 14.5, y: 4.5),
                   controlPoint2: .init(x: 12, y: 1.4))
      canopy.curve(to: .init(x: 13.2, y: 8.5), controlPoint1: .init(x: 11.2, y: 2.5),
                   controlPoint2: .init(x: 13, y: 6))
      canopy.line(to: .init(x: 9.5, y: 7.6))
      canopy.line(to: .init(x: 5.8, y: 8.5))
      canopy.curve(to: .init(x: 9.5, y: 0.75), controlPoint1: .init(x: 6, y: 6),
                   controlPoint2: .init(x: 7.8, y: 2.5))
      canopy.curve(to: .init(x: 4, y: 8), controlPoint1: .init(x: 7, y: 1.4),
                   controlPoint2: .init(x: 4.5, y: 4.5))
      canopy.close()
      canopy.fill()

      let lines = NSBezierPath()
      for side: CGFloat in [-1, 1] {
        for offset in [CGFloat(7), 3] {
          lines.move(to: .init(x: 9.5 + side * offset, y: offset == 7 ? 10.2 : 9.9))
          lines.line(to: .init(x: 9.5 + side * 1.3, y: 14.4))
        }
      }
      lines.lineWidth = 1.15
      lines.lineCapStyle = .round
      lines.stroke()
      NSBezierPath(roundedRect: NSRect(x: 7.5, y: 12.5, width: 4, height: 5.5),
                   xRadius: 1, yRadius: 1).fill()
      NSGraphicsContext.restoreGraphicsState()
      badge?.draw(in: .init(x: 21, y: 1.5, width: 15, height: 15), from: .zero,
                  operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Pairhop"
    return image
  }
}
