// SPDX-License-Identifier: GPL-3.0-only
import Foundation

struct DeviceHandoff: Identifiable {
  enum Destination {
    case glasses, phone

    var button: String {
      switch self {
      case .glasses: "Switch to Pairhop XR"
      case .phone: "Switch to paired iPhone"
      }
    }

    var title: String { button + "?" }

    var detail: String {
      switch self {
      case .glasses:
        "This ends the iPhone session and lets devices with your private Pairhop invitation view the main display. Open your saved Mac in Pairhop XR."
      case .phone:
        "This ends private sharing and lets your paired iPhone start a new session with its usual display access. Tap Start session on your iPhone."
      }
    }
  }

  let id = UUID()
  let destination: Destination
}
