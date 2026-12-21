# Security policy

Use the latest build from main. The first menu release with local phone verification is 0.5.0. Earlier versions treat a scanned QR as authority to view the Mac and should be retired.

## Report privately

[Report a vulnerability privately on GitHub](https://github.com/Samraaj/Pocketdive/security/advisories/new). If you cannot use GitHub’s form, use the contact links on [the maintainer’s profile](https://github.com/Samraaj) to request a private channel before sharing details. Never post working invitations, proof tokens, recordings, personal information or screenshots of live devices in issues or public pull requests.

Include the affected version or commit, OS, browser, connection mode, impact and a minimal reproduction with synthetic media. If you suspect unwanted pairing, end the session on the Mac immediately and check Skydive’s microphone and recent actions. For a leaked native invitation, stop private sharing and rotate the native identity as described in [the handoff](HANDOFF.md#connection-and-privacy-boundaries).

## Invariants for changes

- The QR starts a handshake. New browser sessions require a one-use check performed at the computer. No local approval may come from a peer message. Keep all media and reconnect credentials behind this check.
- Keep one active peer per helper. Only reconnect an approved session with a fresh, authenticated request. Reject replay and cross-session or wrong-purpose ciphertext. Reconnection must leave phone capture off.
- Never forward touch, keyboard, clipboard or arbitrary UI operations to the Mac. Voice is powerful and optional. Keep the voice bridge loopback-only, origin restricted, mutually authenticated and locally approved.
- Preserve certificate pinning and the bearer check for the optional native viewer. Never expose its port to the internet.
- Never log room secrets, URLs with fragments, codes, authorization headers or media. Keep credentials out of the repository, browser bundle and public CI.
- A compromised endpoint, same-origin script or hosting deployment can defeat browser-side protection. Do not add analytics or third-party scripts to the pairing surface. Keep the browser deployment and release signing identities tightly controlled.

Read [privacy and retention](PRIVACY.md) and the [connection design](ARCHITECTURE.md). An independent security audit remains a separate release consideration.

## Trusted iPhone

Pairing once lets the iPhone app reconnect later with no code. This is a standing grant to see the Mac screen, so its limits are part of the design.

- **Where the key lives.** The trust key T exists only in the Mac login Keychain and in the phone Keychain behind Face ID or the passcode. A phone with no passcode set falls back to a Keychain item without that protection; there is nothing to unlock on such a phone, so anyone holding it can reconnect while the Mac is listening. On the Mac it is a login Keychain item that is not synced and is requested as this-device-only when unlocked. The data protection keychain, which would enforce that, needs a provisioning profile the app does not have, so the login Keychain's own protection applies: the item is readable while the login Keychain is unlocked. T reaches the helper only on stdin, is never in argv, environment, files, logs or the UI, and is never in a line the helper prints. The pairing service sees only sha256(T) and ciphertext.
- **Who receives it.** Only the native iPhone app, which declares itself in its sealed answer. The browser client never gets T, so it cannot leak into page JavaScript, and a browser pairing never replaces the stored key. The Mac saves a new key only after the phone confirms it stored it. Saving updates in place, so a failed write keeps the old key.
- **What T can do.** Holding T lets a phone ask the Mac for a fresh encrypted handshake. It does not skip room ownership, nonces or DTLS. When the Mac is unlocked, awake and listening, the app acknowledges visibility itself, so a T holder can start screen capture with nobody at the Mac. That is the point of the feature and the main risk if T leaks.
- **When the Mac listens.** Only while the Mac is awake and unlocked (checked live, not just from notifications), a key is stored, and no other session, private mode or pairing is on screen. Lock, sleep and quit stop it. A `session trusted` from any other state, with a code on screen, or while locked, stops the helper and starts nothing.
- **Replay.** The app remembers the digest of the latest wake the helper accepted, in memory only, and passes it to a relaunched helper so that wake is ignored. Older digests and a restart of the app are not covered; a wake still needs a phone that completes the encrypted handshake, and expires from the service within 60 seconds.
- **Revoking.** Forget on the phone seals a revocation that deletes the Mac's key. It is best effort: it reaches the Mac while it is awake, unlocked and listening, within the five minute close TTL. Forget on the Mac stops any helper that held the key, then seals `close` = `forgot` into the T mailbox (best effort, from a one-shot `-forget` helper that reads `trust <T>` on stdin), then deletes the key. The notice lets the phone drop its key and say so; a failed write never blocks the delete. A delete the Keychain refuses keeps the row, shows "Couldn't forget this iPhone. Try again." and sets a pending flag that blocks every listener start (unlock, wake, End, a helper exit, a display change, the code timer, a finished microphone install) until a later delete works, so the forgotten key is never used again; the notice stays while it is pending. The same holds when a `trust revoked` cannot delete. A new pairing that saves a new key also clears the flag. Ending a session never revokes. A lost phone: choose Forget in the Mac menu (Settings), which removes the only key the Mac will answer to. A new pairing replaces the old key.
- **Records.** There is no audit log of who connected when (out of scope). The pairing trace described in ARCHITECTURE.md records only fixed words, counts and reasons, never T, links, keys, digests or digits.
- **Limits.** One trusted iPhone at a time. Someone who holds both an unlocked phone and its Face ID or passcode can connect while the Mac is unlocked and listening. Run Forget if either device is lost.
