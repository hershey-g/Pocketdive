// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The phone's name, for display only. It arrives from the helper (`device <base64>`) and is
/// untrusted text: no trust, approval or replace decision ever reads it, and it is never traced.
/// The helper cleans it first; this cleans it again, with the same rules.
enum DeviceName {
  static let fallback = "Your iPhone"
  static let maxCharacters = 64
  /// What a stored name is shown as when it is missing or empty after cleaning.
  static func shown(_ raw: String?) -> String {
    guard let raw, case let name = clean(raw), !name.isEmpty else { return fallback }
    return name
  }

  /// Drops control characters (newlines included), line and paragraph separators and bidi
  /// controls, trims, and caps at 64 characters. Empty means missing.
  static func clean(_ raw: String) -> String {
    var scalars = String.UnicodeScalarView()
    for s in raw.unicodeScalars where s.properties.generalCategory != .control && !dropped(s) {
      scalars.append(s)
    }
    let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.unicodeScalars.count > maxCharacters else { return trimmed }
    var capped = String.UnicodeScalarView()
    capped.append(contentsOf: trimmed.unicodeScalars.prefix(maxCharacters))
    return String(capped).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func dropped(_ s: Unicode.Scalar) -> Bool {
    switch s.value {
    case 0x2028, 0x2029, 0x200E, 0x200F, 0x061C, 0x202A...0x202E, 0x2066...0x2069: return true
    default: return false
    }
  }

  /// The value of the helper's `device` line. Nil for anything that is not a usable name.
  static func decode(_ value: String) -> String? {
    guard value.utf8.count <= 400, let data = Data(base64Encoded: value),
      let text = String(data: data, encoding: .utf8)
    else { return nil }
    let name = clean(text)
    return name.isEmpty ? nil : name
  }

  /// This Mac's name for the helper's environment (POCKETDIVE_NAME). Never argv.
  static func thisMac() -> String {
    let raw = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    let name = clean(raw.hasSuffix(".local") ? String(raw.dropLast(6)) : raw)
    return name
  }
}
