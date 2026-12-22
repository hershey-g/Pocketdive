// SPDX-License-Identifier: GPL-3.0-only
import AppKit

enum MenuPlacement {
  // AppKit and the panel use bottom-left screen coordinates, even on displays
  // to the left of, above or below the primary one.
  static func frame(size: CGSize, anchor: CGRect, visible: CGRect, margin: CGFloat = 6) -> CGRect {
    let area = visible.insetBy(dx: margin, dy: margin)
    let width = min(size.width, area.width)
    let height = min(size.height, area.height)
    let x = max(area.minX, min(floor(anchor.midX - width / 2), area.maxX - width))
    let top = min(area.maxY, anchor.minY)
    return CGRect(x: x, y: max(area.minY, top - height), width: width, height: height)
  }
}
