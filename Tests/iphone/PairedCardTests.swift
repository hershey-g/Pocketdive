// SPDX-License-Identifier: GPL-3.0-only
// Acceptance tests for the paired card (iPhone half): names, canReconnect, copy, the answer's `device`.
//
// APIs required in MenuInvite.swift:
//   MenuNames.clean(_ raw: String?) -> String?   (nil means missing)
//   MenuNames.fallbackMac, MenuNames.maxLength
//   MenuTrustedName.record(_ reported: String?, trustedID: String, in: UserDefaults)
//   MenuTrustedName.shown(trustedID: String?, in: UserDefaults) -> String
//   MenuTrustedName.clear(in: UserDefaults)
//   MenuTrustedName.mayRecord(beganTrusted: Bool, holdsSavedKey: Bool) -> Bool
//   MenuTrust.canReconnect(savedTrusted: Bool, holdsKey: Bool, trustDeleted: Bool) -> Bool
//   MenuTrust.message(_ notice: MenuNotice, canReconnect: Bool, pairing: Bool) -> String
//   MenuTrust.macEndedMessage(canReconnect:), waitingMessage(canReconnect:), homeSubtitle(trusted:savedCount:)
//   MenuTrust.helpEndNote(canReconnect:), voiceRestartStep(canReconnect:)
//   MenuRoute(report:), .label; MenuTrustedName.recordConnection/detail; MenuTrust.lastConnectedLine
//   MenuAnswer.make(nonce:answer:resuming:device:) -> MenuAnswer
import Foundation

extension TrustTests {
  static func answerJSON(_ answer: MenuAnswer) -> [String: Any] {
    let data = (try? JSONEncoder().encode(answer)) ?? Data()
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
  }

  static func pairedCard() {
    // Connect label.
    check("card: Start session label", MenuTrust.connectLabel == "Start session")
    check("card: start reason has no dashes", !MenuTrust.startReason.contains("\u{2014}"))

    // Name cleaning.
    check("name: plain", MenuNames.clean("Studio Mac") == "Studio Mac")
    check("name: nil is missing", MenuNames.clean(nil) == nil)
    check("name: empty is missing", MenuNames.clean("") == nil)
    check("name: blanks are missing", MenuNames.clean("  \t \n ") == nil)
    check("name: trimmed", MenuNames.clean("  Studio Mac \n") == "Studio Mac")
    check("name: control characters dropped", MenuNames.clean("Stu\u{0}dio\u{7} M\u{1b}ac") == "Studio Mac")
    check("name: newlines dropped", MenuNames.clean("Studio\r\nMac") == "StudioMac")
    check("name: line separators dropped", MenuNames.clean("A\u{2028}B\u{2029}C") == "ABC")
    check("name: bidi overrides dropped", MenuNames.clean("a\u{202e}b\u{202a}c\u{202c}d\u{2066}e\u{2069}f") == "abcdef")
    check("name: only bidi is missing", MenuNames.clean("\u{202e}\u{2066}") == nil)
    check("name: apostrophe and unicode kept", MenuNames.clean("Hershey\u{2019}s Mac \u{1F4BB}") == "Hershey\u{2019}s Mac \u{1F4BB}")
    let long = String(repeating: "x", count: 100)
    check("name: capped at 64", MenuNames.clean(long)?.unicodeScalars.count == 64 && MenuNames.maxLength == 64)
    check("name: exactly 64 kept", MenuNames.clean(String(repeating: "y", count: 64))?.count == 64)
    check("name: cap then trim", MenuNames.clean(String(repeating: "z", count: 63) + "  tail") == String(repeating: "z", count: 63))
    check("name: fallback", MenuNames.fallbackMac == "Your Mac")

    // Name bookkeeping, next to the trusted id.
    let suite = "pocketdive.test.names"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    check("book: nothing saved shows the fallback", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Your Mac")
    MenuTrustedName.record("Studio Mac", trustedID: "a", in: defaults)
    check("book: shows the saved name", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Studio Mac")
    check("book: never shows for a different trusted Mac", MenuTrustedName.shown(trustedID: "b", in: defaults) == "Your Mac")
    check("book: never shows with no trusted id", MenuTrustedName.shown(trustedID: nil, in: defaults) == "Your Mac")
    MenuTrustedName.record(nil, trustedID: "a", in: defaults)
    check("book: missing never overwrites", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Studio Mac")
    MenuTrustedName.record("  \u{202e} ", trustedID: "a", in: defaults)
    check("book: empty never overwrites", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Studio Mac")
    MenuTrustedName.record("Renamed Mac", trustedID: "a", in: defaults)
    check("book: a good name updates", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Renamed Mac")
    MenuTrustedName.record(nil, trustedID: "b", in: defaults)
    check("book: a new trusted Mac with no name drops the old name", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Your Mac")
    MenuTrustedName.record("Laptop", trustedID: "b", in: defaults)
    check("book: new Mac name", MenuTrustedName.shown(trustedID: "b", in: defaults) == "Laptop")
    check("book: old id no longer matches", MenuTrustedName.shown(trustedID: "a", in: defaults) == "Your Mac")
    MenuTrustedName.record(String(repeating: "q", count: 90), trustedID: "b", in: defaults)
    check("book: stored name is cleaned", MenuTrustedName.shown(trustedID: "b", in: defaults).unicodeScalars.count == 64)
    MenuTrustedName.clear(in: defaults)
    check("book: Forget clears", MenuTrustedName.shown(trustedID: "b", in: defaults) == "Your Mac")
    check("book: nothing left in defaults", defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("pocketdive.trusted") }.isEmpty)
    defaults.removePersistentDomain(forName: suite)

    // Who may rename the saved Mac.
    check("record: began trusted", MenuTrustedName.mayRecord(beganTrusted: true, holdsSavedKey: false))
    check("record: holds the saved key", MenuTrustedName.mayRecord(beganTrusted: false, holdsSavedKey: true))
    check("record: Keep current session may not", !MenuTrustedName.mayRecord(beganTrusted: false, holdsSavedKey: false))

    // canReconnect: true whenever a trusted Mac is saved.
    check("reconnect: saved", MenuTrust.canReconnect(savedTrusted: true, holdsKey: false, trustDeleted: false))
    check("reconnect: nothing saved", !MenuTrust.canReconnect(savedTrusted: false, holdsKey: false, trustDeleted: false))
    check("reconnect: held key", MenuTrust.canReconnect(savedTrusted: false, holdsKey: true, trustDeleted: false))
    check("reconnect: deleted wins", !MenuTrust.canReconnect(savedTrusted: true, holdsKey: true, trustDeleted: true))

    // Copy: with a trusted Mac no message tells the person to scan.
    let notices: [MenuNotice] = [
      .unverified, .viewerClosed, .connectionEnded, .couldNotConnect, .noScreenRecording,
    ]
    for notice in notices {
      let on = MenuTrust.message(notice, canReconnect: true, pairing: false)
      check("copy: \(notice) says Start session", on.contains("Start session"))
      check("copy: \(notice) never says scan", !on.lowercased().contains("scan") && !on.contains("QR"))
      let first = MenuTrust.message(notice, canReconnect: true, pairing: true)
      check("copy: \(notice) first pairing keeps the scan wording", first.contains("Scan") || first.contains("scan"))
      let none = MenuTrust.message(notice, canReconnect: false, pairing: false)
      check("copy: \(notice) without a trusted Mac scans", none.contains("Scan") || none.contains("scan"))
      for text in [on, first, none] {
        check("copy: \(notice) no dashes", !text.contains("\u{2014}") && !text.contains("\u{2013}"))
      }
    }
    check("copy: unverified exact", MenuTrust.message(.unverified, canReconnect: false, pairing: false)
      == "The screen session could not be verified. Scan a fresh QR.")
    check("copy: unverified on a trusted Mac", MenuTrust.message(.unverified, canReconnect: true, pairing: false)
      == "The screen session could not be verified. Tap Start session to try again.")
    check("copy: Mac ended, trusted", MenuTrust.macEndedMessage(canReconnect: true)
      == "The Mac ended this session. Tap Start session to reconnect.")
    check("copy: Mac ended, not trusted", MenuTrust.macEndedMessage(canReconnect: false)
      == "The Mac ended this session. Scan a fresh QR to reconnect.")
    check("copy: waiting, trusted", MenuTrust.waitingMessage(canReconnect: true).contains("Start session"))
    check("copy: waiting, trusted never says Connect to your Mac", !MenuTrust.waitingMessage(canReconnect: true).contains("Connect to your Mac"))
    check("copy: help End note, trusted", !MenuTrust.helpEndNote(canReconnect: true).contains("scan"))
    check("copy: help End note, not trusted", MenuTrust.helpEndNote(canReconnect: false).contains("scan"))
    check("copy: voice step, trusted", !MenuTrust.voiceRestartStep(canReconnect: true).body.lowercased().contains("scan")
      && !MenuTrust.voiceRestartStep(canReconnect: true).title.lowercased().contains("scan"))
    check("copy: forgotten still says scan", MenuTrust.forgottenMessage.contains("Scan a fresh QR"))
    for text in [
      MenuTrust.macEndedMessage(canReconnect: true), MenuTrust.waitingMessage(canReconnect: true),
      MenuTrust.waitingMessage(canReconnect: false), MenuTrust.helpEndNote(canReconnect: true),
      MenuTrust.helpEndNote(canReconnect: false), MenuTrust.pairedTitle, MenuTrust.forgetLabel,
      MenuTrust.homeSubtitle(trusted: true, savedCount: 0), MenuTrust.homeSubtitle(trusted: true, savedCount: 2),
      MenuTrust.homeSubtitle(trusted: false, savedCount: 0), MenuTrust.homeSubtitle(trusted: false, savedCount: 3),
    ] {
      check("copy: no dashes in \"\(text.prefix(24))\"", !text.contains("\u{2014}") && !text.contains("\u{2013}"))
    }
    check("home: paired title", MenuTrust.pairedTitle == "Paired computer")
    check("home: forget label", MenuTrust.forgetLabel == "Forget this Mac")
    check("home: trusted subtitle is not No paired computers",
      !MenuTrust.homeSubtitle(trusted: true, savedCount: 0).contains("No paired computers"))
    check("home: empty subtitle", MenuTrust.homeSubtitle(trusted: false, savedCount: 0) == "No paired computers")
    check("home: saved subtitle", MenuTrust.homeSubtitle(trusted: false, savedCount: 2) == "2 paired \u{00b7} Tap to connect")
    check("home: trusted counts the Mac", MenuTrust.homeSubtitle(trusted: true, savedCount: 2) == "3 paired \u{00b7} Tap to connect")

    // The answer: `device` on every join, the three flags on the first join only.
    let sdp = MenuDescription(type: "answer", sdp: "x")
    let first = answerJSON(MenuAnswer.make(nonce: "n", answer: sdp, resuming: false, device: "My iPhone"))
    check("answer: first join has device", first["device"] as? String == "My iPhone")
    check("answer: first join keeps native, repeats, entry",
      first["native"] as? Bool == true && first["repeats"] as? Bool == true && first["entry"] as? Bool == true)
    let resume = answerJSON(MenuAnswer.make(nonce: "n", answer: sdp, resuming: true, device: "My iPhone"))
    check("answer: resume has device", resume["device"] as? String == "My iPhone")
    check("answer: resume has none of the three flags",
      resume["native"] == nil && resume["repeats"] == nil && resume["entry"] == nil)
    let nameless = answerJSON(MenuAnswer.make(nonce: "n", answer: sdp, resuming: false, device: nil))
    check("answer: no device key when missing", nameless["device"] == nil)
    check("answer: nonce and answer kept", resume["nonce"] as? String == "n" && resume["answer"] != nil)
    pairedCardDetail()
  }

  static func pairedCardDetail() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    let en = Locale(identifier: "en_US")
    func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
      cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    let now = at(2026, 12, 21, 15, 0)
    func line(_ time: Date?, _ route: MenuRoute?) -> String? {
      MenuTrust.lastConnectedLine(time: time, route: route, now: now, calendar: cal, locale: en)
    }

    // The route word from the page.
    check("route: local", MenuRoute(report: "local") == .local)
    check("route: internet", MenuRoute(report: "internet") == .internet)
    for odd in [nil, "", "LOCAL", "192.168.1.5", "wifi", "local ", "internet\n"] as [String?] {
      check("route: odd value \(odd?.count ?? -1) chars is nothing", MenuRoute(report: odd) == nil)
    }
    check("route: wording local", MenuRoute.local.label == "Same network")
    check("route: wording internet", MenuRoute.internet.label == "Over the internet")

    // The line under the name.
    check("line: today", line(at(2026, 12, 21, 13, 45), .local) == "Last connected today 1:45 PM \u{00b7} Same network")
    check("line: today, internet", line(at(2026, 12, 21, 0, 5), .internet) == "Last connected today 12:05 AM \u{00b7} Over the internet")
    check("line: yesterday", line(at(2026, 12, 20, 23, 59), .internet) == "Last connected yesterday \u{00b7} Over the internet")
    check("line: this year date", line(at(2026, 12, 3, 9, 0), .local) == "Last connected Dec 3 \u{00b7} Same network")
    check("line: older year date", line(at(2025, 11, 30, 9, 0), .local) == "Last connected Nov 30, 2025 \u{00b7} Same network")
    check("line: time only", line(at(2026, 12, 21, 13, 45), nil) == "Last connected today 1:45 PM")
    check("line: route only", line(nil, .local) == "Same network")
    check("line: neither shows no line", line(nil, nil) == nil)
    check("line: a future time counts as today", line(at(2026, 12, 21, 18, 0), nil) == "Last connected today 6:00 PM")
    check("line: no dashes", !(line(at(2026, 12, 21, 13, 45), .local) ?? "").contains("\u{2014}")
      && !(line(at(2026, 12, 21, 13, 45), .local) ?? "").contains("\u{2013}"))
    check("line: no odd spaces", !(line(at(2026, 12, 21, 13, 45), .local) ?? "").contains("\u{202f}")
      && !(line(at(2026, 12, 21, 13, 45), .local) ?? "").contains("\u{00a0}"))

    // Bookkeeping, tied to the trusted id exactly like the name.
    let suite = "pocketdive.test.detail"
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    func shown(_ id: String?) -> String? { MenuTrustedName.detail(trustedID: id, now: now, calendar: cal, locale: en, in: d) }
    check("detail: nothing saved", shown("a") == nil)
    MenuTrustedName.recordConnection(at: at(2026, 12, 21, 13, 45), route: .local, trustedID: "a", in: d)
    check("detail: saved", shown("a") == "Last connected today 1:45 PM \u{00b7} Same network")
    check("detail: never for another Mac", shown("b") == nil && shown(nil) == nil)
    MenuTrustedName.recordConnection(at: at(2026, 12, 21, 14, 10), route: nil, trustedID: "a", in: d)
    check("detail: missing route keeps the old one", shown("a") == "Last connected today 2:10 PM \u{00b7} Same network")
    MenuTrustedName.recordConnection(at: nil, route: .internet, trustedID: "a", in: d)
    check("detail: route change keeps the time", shown("a") == "Last connected today 2:10 PM \u{00b7} Over the internet")
    MenuTrustedName.record("Studio Mac", trustedID: "a", in: d)
    check("detail: a name does not touch it", shown("a") == "Last connected today 2:10 PM \u{00b7} Over the internet")
    MenuTrustedName.record(nil, trustedID: "a", in: d)
    check("detail: a missing name does not touch it", shown("a") != nil)
    MenuTrustedName.recordConnection(at: at(2026, 12, 21, 14, 30), route: nil, trustedID: "b", in: d)
    check("detail: a different Mac starts clean, no old route", shown("b") == "Last connected today 2:30 PM")
    check("detail: old Mac no longer shows", shown("a") == nil)
    check("detail: a different Mac drops the old name", MenuTrustedName.shown(trustedID: "a", in: d) == "Your Mac"
      && MenuTrustedName.shown(trustedID: "b", in: d) == "Your Mac")
    MenuTrustedName.record("Laptop", trustedID: "b", in: d)
    MenuTrustedName.clear(in: d)
    check("detail: Forget clears it", shown("b") == nil && MenuTrustedName.shown(trustedID: "b", in: d) == "Your Mac")
    check("detail: nothing left", d.dictionaryRepresentation().keys.filter { $0.hasPrefix("pocketdive.trusted") }.isEmpty)
    MenuTrustedName.recordConnection(at: nil, route: nil, trustedID: "c", in: d)
    check("detail: nothing known shows no line", shown("c") == nil)
    d.removePersistentDomain(forName: suite)
  }
}
