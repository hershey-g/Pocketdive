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

- **Where the key lives.** The trust key T exists only in the Mac login Keychain (this device only, when unlocked) and in the phone Keychain behind Face ID or the passcode. It reaches the helper only on stdin, is never in argv, environment, files, logs or the UI, and is never in a line the helper prints. The pairing service sees only sha256(T) and ciphertext.
- **What T can do.** Holding T lets a phone ask the Mac for a fresh encrypted handshake. It does not skip room ownership, nonces, DTLS or the visible acknowledgement from the Mac app. The wake carries no screen or microphone access by itself.
- **When the Mac listens.** Only while the Mac is awake and unlocked, a key is stored, and no other session, private mode or pairing is on screen. Lock, sleep and quit stop it. A `session trusted` from any other state, or with a code on screen, stops the helper and starts nothing.
- **Replay.** A recorded wake is accepted at most once per Mac session, and the app passes the last accepted wake digest to a relaunched helper so a leftover wake is ignored.
- **Revoking.** Forget on the phone seals a revocation that deletes the Mac's key. Forget on the Mac deletes the key at once. Ending a session never revokes. A lost phone: choose Forget in the Mac menu (Settings), which removes the only key the Mac will answer to. A new pairing replaces the old key.
- **Limits.** One trusted iPhone at a time. Someone who holds both an unlocked phone and its Face ID or passcode can connect while the Mac is unlocked and listening. A stolen Mac Keychain item is bound to that device. Run Forget if either device is lost.
