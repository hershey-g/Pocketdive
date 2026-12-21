// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The six digits the Mac shows and the iPhone enters. The Mac prints them
/// large next to the link. They never travel in the link, the QR or any
/// server. Only ASCII digits 0-9 count, so full-width and other scripts never
/// pass for a code.
enum PairCode {
  private static func asciiDigits(_ raw: String) -> String {
    String(decoding: raw.utf8.filter { (48...57).contains($0) }, as: UTF8.self)
  }

  /// `730-915` for exactly six ASCII digits, "" for anything else.
  static func display(_ digits: String) -> String {
    guard digits.utf8.count == 6, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return "" }
    return String(digits.prefix(3)) + "-" + String(digits.suffix(3))
  }

  /// The first six ASCII digits of whatever was typed or pasted.
  static func digits(_ raw: String) -> String {
    String(asciiDigits(raw).prefix(6))
  }

  /// The text for the legacy field: a hyphen after the third digit, but only
  /// once a fourth exists, so deleting the digit after it never traps the cursor.
  static func field(_ raw: String) -> String {
    let d = digits(raw)
    guard d.count > 3 else { return d }
    return String(d.prefix(3)) + "-" + String(d.dropFirst(3))
  }

  /// The line under the code. Neutral until the phone has said which check it does.
  static func label(entry: Bool) -> String {
    entry ? "Enter this on your iPhone" : "Your iPhone will ask for this code."
  }
  /// Shown with the legacy field, where the person types a code on the Mac.
  static let legacyWarning = "Only type a code your own iPhone is showing."

  static func isComplete(_ raw: String) -> Bool { digits(raw).count == 6 }
}
