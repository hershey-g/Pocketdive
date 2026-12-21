// SPDX-License-Identifier: GPL-3.0-only
// Acceptance tests for the iPhone side of "the Mac shows the code, the iPhone enters it".
// Compiled standalone on macOS with MenuInvite.swift only, so everything here is pure logic with no UIKit.
//
// APIs required in MenuInvite.swift:
//
//   struct MenuAnswer: Encodable { ...; var entry: Bool? }
//       Declared in the sealed answer beside native/repeats. Omitted from the JSON when nil.
//   MenuTrust.entryFlag(resuming: Bool) -> Bool?
//       true on a first join from a QR or link, nil on a resume (exactly like nativeFlag).
//
//   enum MenuCodeEntry {
//     static let prompt: String            // "Enter the code shown in the Pocketdive menu on your Mac."
//     static let checking: String          // starts with "Checking" (shown until approved or failed)
//     static func digits(_ raw: String) -> String        // ASCII 0-9 only, first six kept
//     static func field(_ raw: String) -> String         // "123-456": hyphen after the 3rd digit, only once a 4th exists
//     static func isComplete(_ raw: String) -> Bool      // six digits after normalizing
//     static func submission(_ raw: String) -> String?   // Return/Go: the six digits when complete, else nil
//     static func canSubmit(_ raw: String, alreadySent: Bool) -> Bool   // complete and nothing sent yet (one attempt)
//     static func message(_ typed: String) -> String?    // exactly {"type":"code","code":"NNNNNN"}; nil unless complete
//     static func onVerify(declaredEntry: Bool) -> MenuVerifyHandling
//     static let wrongCode: String         // "That code didn't match. Open the Pocketdive menu for a new code."
//     static func endedMessage(codeSent: Bool, approved: Bool) -> String?
//         wrongCode when the session ended after a code was sent and before approval; nil otherwise.
//   }
//   struct MenuVerifyHandling: Equatable { var showDigits: Bool; var discardTypedCode: Bool }
//
// The send rule (the code goes out only after the Mac's {"type":"entry"} signal, so a build 8 to 10 helper, which fails
// ANY packet after `ready`, never receives it) lives in the page: see the sendCode tests in
// scripts/test_menu_transport.mjs.
import Foundation

extension TrustTests {
  static func entry() {
    contractEntry()
    formatting()
    fallback()
    copy()
  }

  private static func json(_ answer: MenuAnswer) -> [String: Any] {
    let data = (try? JSONEncoder().encode(answer)) ?? Data()
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
  }

  private static func contractEntry() {
    let description = MenuDescription(type: "answer", sdp: "v=0")
    check("entry: first join declares entry", MenuTrust.entryFlag(resuming: false) == true)
    check("entry: a resume never declares entry", MenuTrust.entryFlag(resuming: true) == nil)
    func answer(resuming: Bool) -> [String: Any] {
      json(
        MenuAnswer(
          nonce: "n", answer: description, native: MenuTrust.nativeFlag(resuming: resuming),
          repeats: MenuTrust.repeatsFlag(resuming: resuming), entry: MenuTrust.entryFlag(resuming: resuming)))
    }
    let first = answer(resuming: false)
    let resume = answer(resuming: true)
    check("entry: sealed answer has entry true", first["entry"] as? Bool == true)
    check("entry: sealed answer keeps native, repeats, nonce and answer",
      first["native"] as? Bool == true && first["repeats"] as? Bool == true && first["nonce"] as? String == "n"
        && (first["answer"] as? [String: String])?["type"] == "answer")
    check("entry: a resume omits the field", resume["entry"] == nil)
    check("entry: sent exactly when native is",
      (first["entry"] != nil) == (first["native"] != nil) && (resume["entry"] != nil) == (resume["native"] != nil))
    // Builds that never heard of entry still encode the same answer.
    let old = json(MenuAnswer(nonce: "n", answer: description, native: true, repeats: true))
    check("entry: absent unless set", old["entry"] == nil && old["native"] as? Bool == true)

    // The data channel message, byte for byte.
    check("code message: exact JSON", MenuCodeEntry.message("730915") == #"{"type":"code","code":"730915"}"#)
    check("code message: leading zeros kept", MenuCodeEntry.message("004217") == #"{"type":"code","code":"004217"}"#)
    check("code message: typed with the hyphen", MenuCodeEntry.message("730-915") == #"{"type":"code","code":"730915"}"#)
    check("code message: pasted with spaces", MenuCodeEntry.message(" 730 915 ") == #"{"type":"code","code":"730915"}"#)
    check("code message: never for an incomplete code", MenuCodeEntry.message("73091") == nil && MenuCodeEntry.message("") == nil)
    check("code message: never for non ASCII digits", MenuCodeEntry.message("７３０９１５") == nil)
    if let text = MenuCodeEntry.message("730-915"), let data = text.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: String]
    {
      check("code message: two string keys, type and code", object == ["type": "code", "code": "730915"])
    } else {
      check("code message: parses as JSON", false)
    }
  }

  private static func formatting() {
    let field: [(String, String)] = [
      ("", ""), ("1", "1"), ("12", "12"), ("123", "123"), ("1234", "123-4"), ("12345", "123-45"),
      ("123456", "123-456"), ("1234567", "123-456"), ("123456789", "123-456"),
      ("123-456", "123-456"), ("123 456", "123-456"), (" 123456 ", "123-456"), ("123456\n", "123-456"),
      ("12-3456", "123-456"), ("1 2 3 4 5 6", "123-456"), ("Code: 123-456", "123-456"), ("123-45", "123-45"),
      ("123-", "123"), ("-", ""), ("abc", ""), ("abc12d3", "123"),
      ("１２３４５６", ""), ("١٢٣٤٥٦", ""), ("12３456", "124-56"),
    ]
    for (input, want) in field {
      check("field(\(input.debugDescription)) = \(want.debugDescription)", MenuCodeEntry.field(input) == want)
    }
    for input in ["", "1", "1234", "123-456", "123 456", "1234567", "Code: 12-3456"] {
      let once = MenuCodeEntry.field(input)
      check("field is stable for \(input.debugDescription)", MenuCodeEntry.field(once) == once)
    }
    check("digits: strips hyphen and spaces", MenuCodeEntry.digits("123-456") == "123456" && MenuCodeEntry.digits(" 12 34-56 78") == "123456")
    check("digits: ASCII only", MenuCodeEntry.digits("１２３") == "" && MenuCodeEntry.digits("") == "")
    for (typed, complete) in [
      ("123456", true), ("123-456", true), (" 123 456 ", true), ("1234567", true), ("12345", false), ("123-45", false),
      ("", false), ("12345a", false), ("１２３４５６", false),
    ] {
      check("isComplete(\(typed.debugDescription)) is \(complete)", MenuCodeEntry.isComplete(typed) == complete)
    }
    // Return or Go submits once six digits are in, and never before.
    check("return: six digits submit", MenuCodeEntry.submission("730-915") == "730915")
    check("return: pasted with spaces submits the digits", MenuCodeEntry.submission("730 915") == "730915")
    check("return: five digits do not submit", MenuCodeEntry.submission("730-91") == nil)
    check("return: empty does not submit", MenuCodeEntry.submission("") == nil)
    check("submit: enabled with six digits and nothing sent", MenuCodeEntry.canSubmit("730-915", alreadySent: false))
    check("submit: disabled with five digits", !MenuCodeEntry.canSubmit("730-91", alreadySent: false))
    check("submit: disabled once the one attempt went out", !MenuCodeEntry.canSubmit("730-915", alreadySent: true))
  }

  private static func fallback() {
    // A build 8 to 10 helper sends `verify` even to a phone that declared entry. The phone then shows
    // the digits (today's screen) and drops anything the person had typed: it must never be sent.
    let entry = MenuCodeEntry.onVerify(declaredEntry: true)
    check("fallback: legacy verify after entry shows the digits", entry.showDigits)
    check("fallback: a typed code is dropped, never sent", entry.discardTypedCode)
    let plain = MenuCodeEntry.onVerify(declaredEntry: false)
    check("fallback: a phone that never declared entry shows the digits", plain.showDigits)
    check("fallback: nothing to discard without entry", !plain.discardTypedCode)
    check("fallback: handling is a comparable value", entry == MenuVerifyHandling(showDigits: true, discardTypedCode: true))
  }

  private static func copy() {
    let wrong = MenuCodeEntry.wrongCode.replacingOccurrences(of: "\u{2019}", with: "'")
    check("copy: wrong code", wrong == "That code didn't match. Open the Pocketdive menu for a new code.")
    check("copy: wrong code has no dashes", !wrong.contains("\u{2014}") && !wrong.contains("\u{2013}"))
    check("wrong code: shown when the session ends after a code was sent, before approval",
      MenuCodeEntry.endedMessage(codeSent: true, approved: false) == MenuCodeEntry.wrongCode)
    check("wrong code: not once approved", MenuCodeEntry.endedMessage(codeSent: true, approved: true) == nil)
    check("wrong code: not when no code was sent", MenuCodeEntry.endedMessage(codeSent: false, approved: false) == nil)
    check("wrong code: not on an approved session with no code", MenuCodeEntry.endedMessage(codeSent: false, approved: true) == nil)
    check("copy: prompt", MenuCodeEntry.prompt == "Enter the code shown in the Pocketdive menu on your Mac.")
    check("copy: checking", MenuCodeEntry.checking.hasPrefix("Checking") && MenuCodeEntry.checking.count < 20)
    for (name, text) in [("prompt", MenuCodeEntry.prompt), ("checking", MenuCodeEntry.checking)] {
      check("copy: no dashes in \(name)", !text.contains("\u{2014}") && !text.contains("\u{2013}") && !text.isEmpty)
    }
  }
}
