// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import os
import UIKit

#if DEBUG
  let menuLog = Logger(subsystem: "local.pocketdive.client", category: "menu")
  // Debug builds only. Never pass a pairing key or link here.
  func menuTrace(_ message: String) {
    menuLog.notice("\(message, privacy: .public)")
    print("[menu]", message)
  }
#endif

struct MenuOffer: Decodable {
  let nonce: String
  let offer: MenuDescription
  let iceServers: [ICEServer]?
  /// The Mac can free its listener early for a phone that opts in. Absent on older Macs.
  let fastRetry: Bool?

  struct ICEServer: Decodable {
    let urls: [String]
    let username: String?
    let credential: String?

    enum CodingKeys: CodingKey { case urls, username, credential }

    init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      if let url = try? fields.decode(String.self, forKey: .urls) {
        urls = [url]
      } else {
        urls = try fields.decode([String].self, forKey: .urls)
      }
      username = try fields.decodeIfPresent(String.self, forKey: .username)
      credential = try fields.decodeIfPresent(String.self, forKey: .credential)
      let pattern = #"^(?:stun|turn|turns):(?:turn|stun)\.cloudflare\.com:[0-9]+(?:\?transport=(?:udp|tcp))?$"#
      guard !urls.isEmpty,
        urls.allSatisfy({ $0.range(of: pattern, options: .regularExpression) != nil })
      else { throw MenuPairError.invalid }
    }

    var configuration: [String: Any] {
      var fields: [String: Any] = ["urls": urls]
      fields["username"] = username
      fields["credential"] = credential
      return fields
    }
  }
}

private final class MenuPairHTTP: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
  ) async -> URLRequest? { nil }
}

struct MenuSignaling {
  private struct Request: Encodable {
    let action: String
    let id: String
    let slot: String?
    var box: String?
  }

  private struct Reply: Decodable {
    let box: String?
    let closed: String?
  }

  let invite: MenuInvite

  private func openSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 10
    config.timeoutIntervalForResource = 10
    config.urlCredentialStorage = nil
    return URLSession(configuration: config, delegate: MenuPairHTTP(), delegateQueue: nil)
  }

  func wake(until deadline: ContinuousClock.Instant) async throws -> MenuInvite {
    let session = openSession()
    defer { session.invalidateAndCancel() }
    let status = try await post(Request(action: "resume", id: invite.id, slot: nil), using: session)
    // end (the phone ended it) or forgot (the Mac forgot this phone) both mean this key is dead.
    if let closed = status.closed, let value = try? invite.open("close", closed, as: String.self),
      MenuTrust.closeMeansForgotten(value)
    {
      throw MenuPairError.ended(value)
    }
    try Task.checkCancellation()
    guard MenuTrust.savedBudget(remaining: (deadline - .now) / .seconds(1), answered: false) != nil else { throw MenuPairError.expired }
    let key = MenuInvite.freshKey()
    guard let next = invite.rekey(key) else { throw MenuPairError.invalid }
    let wake = try invite.seal("wake", key)
    _ = try await post(Request(action: "resume", id: invite.id, slot: "wake", box: wake), using: session)
    return next
  }

  /// Seals close=end into this mailbox. True when the server took it.
  @discardableResult
  func revoke() async -> Bool {
    let session = openSession()
    defer { session.invalidateAndCancel() }
    guard let box = try? invite.seal("close", "end") else { return false }
    do {
      _ = try await post(Request(action: "resume", id: invite.id, slot: "close", box: box), using: session)
      return true
    } catch {
      return false
    }
  }

  /// Returns whether the sealed answer opted in to the fast retry.
  @discardableResult
  func join(
    resuming: Bool = false, onHello: () async throws -> Void = {},
    fastRetry: (MenuOffer) async -> Bool = { _ in false },
    answer: (MenuOffer) async throws -> MenuDescription
  ) async throws -> Bool {
    let session = openSession()
    defer { session.invalidateAndCancel() }

    let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { bytes in
      bytes.map { String(format: "%02x", $0) }.joined()
    }
    let hello = Request(action: "send", id: invite.id, slot: "hello", box: try invite.seal("hello", nonce))
    let retryDelays = MenuPace.helloDelays(resuming: resuming)
    try await postHello(hello, using: session, retryDelays: retryDelays)

    try await onHello()

    // The pairing cache can briefly answer 410 from an instance that has not
    // seen the room yet. Like the Mac helper, retry a few times before giving
    // up; starting over would rotate the key the Mac is already working on.
    var misses = 0
    var empty = 0
    while !Task.isCancelled {
      let reply: Reply
      do {
        reply = try await post(Request(action: "read", id: invite.id, slot: "offer"), using: session)
        misses = 0
      } catch MenuPairError.expired where misses < 6 {
        misses += 1
        try await Task.sleep(for: .milliseconds(650))
        continue
      }
      if let box = reply.box {
        let offer = try invite.open("offer", box, as: MenuOffer.self)
        guard offer.nonce == nonce, offer.offer.type == "offer" else { throw MenuPairError.invalid }
        let description = try await answer(offer)
        guard description.type == "answer", !description.sdp.isEmpty else { throw MenuPairError.invalid }
        // The phone's name goes on every join, a resume included. Display only; cleaned in MenuNames.
        let device = await MainActor.run { UIDevice.current.name }
        let fast = await fastRetry(offer)
        let sealed = try invite.seal(
          "answer",
          MenuAnswer.make(nonce: nonce, answer: description, resuming: resuming, device: device, fastRetry: fast))
        // Resending the identical answer is idempotent on the server.
        let send = Request(action: "send", id: invite.id, slot: "answer", box: sealed)
        for attempt in 0... {
          do {
            _ = try await post(send, using: session)
            return fast
          } catch MenuPairError.expired where attempt < 3 {
            try await Task.sleep(for: .milliseconds(450 * (attempt + 1)))
          }
        }
      }
      try await Task.sleep(for: .milliseconds(MenuPace.offerDelay(resuming: resuming, miss: empty)))
      empty += 1
    }
    throw CancellationError()
  }

  private func postHello(_ hello: Request, using session: URLSession, retryDelays: [Int]) async throws {
    for delay in retryDelays {
      do {
        _ = try await post(hello, using: session)
        return
      } catch MenuPairError.expired {
        try await Task.sleep(for: .milliseconds(delay))
      }
    }
    _ = try await post(hello, using: session)
  }

  private func post(_ payload: Request, using session: URLSession) async throws -> Reply {
    var request = URLRequest(url: invite.endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(invite.origin, forHTTPHeaderField: "Origin")
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.httpBody = try JSONEncoder().encode(payload)
    let (data, response) = try await session.data(for: request)
    #if DEBUG
      menuTrace("post \(payload.action) \(payload.slot ?? "-") -> \((response as? HTTPURLResponse)?.statusCode ?? 0)")
    #endif
    switch (response as? HTTPURLResponse)?.statusCode {
    case 200: return try JSONDecoder().decode(Reply.self, from: data)
    case 409: throw MenuPairError.used
    case 410: throw MenuPairError.expired
    default: throw MenuPairError.unavailable
    }
  }
}
