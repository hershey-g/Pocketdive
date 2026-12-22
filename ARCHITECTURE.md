# How Pocketdive connects

## Why the original worked best on the same Wi-Fi

Private viewers connect to a private IPv4 address from their saved R1 invitation. The Mac menu app starts a Go helper that listens for a pinned TLS WebSocket on TCP 49721. The viewer needs a route to that address. Trusted Wi-Fi often provides one. A VPN can also work, while guest Wi-Fi with client isolation can fail.

The native endpoint rejects browser origins and requires a bearer header and an app-pinned certificate. Keep it private. Do not port-forward the host.

The main display is shared by default. When the Mac user enables **Share a second display** before starting **Sharing**, any holder of a valid R1 invitation can request a single JPEG with the main display and first extended display side by side. The option starts off when the Mac app launches and applies to new and existing invitations for that sharing session. Viewers that use the original frame request still receive the main display.

## The default path

1. **Open the menu.** The Mac checks Skydive, microphone setup and macOS permissions. The user can opt into a screen and camera session while voice is unavailable. Swift enumerates the active displays, main display first, and gives the helper that list.
2. **Scan once.** The helper creates a short-lived room and the menu renders the private browser link. A one-use 256-bit key stays in the URL fragment. The phone removes it from the address bar. Possession of the QR allows a handshake attempt. Keep it private to avoid an unwanted pairing request. Unused codes rotate after 105 seconds. Closing the menu before connecting terminates the helper.
3. **Negotiate WebRTC.** The helper and phone exchange encrypted descriptions through the Vercel pairing API. The room ID is a SHA-256 digest of the key. AES-GCM binds messages to their slot, and both peers check a random nonce. Vercel serves the web client and temporarily stores ciphertext, an expiry and a hash of a separate owner token. Pairing has a two-minute deadline. The host requests room deletion after exchanging descriptions. Cache entries expire after five minutes. Vercel and other network providers can see connection metadata.
4. **Authorize one phone.** After both data channels open, the helper generates six random digits, sends them only inside the encrypted data channel and waits for the user to enter them on the Mac. The helper only accepts a local answer through its parent pipe, once, for at most one minute within the two-minute handshake deadline. Wrong input, closed pipe or unsolicited media cancels pairing. The menu closes before its separate acknowledgement permits capture. Only then is a welcome containing a recovery key sent. The main display appears automatically. Switching sends a list index. The helper checks the index against the approved list, then captures that display with ScreenCaptureKit. A new monitor requires a fresh connection.
5. **Handle interruption.** The Mac sends a recovery key inside the encrypted channel. Transport loss or a control gap over 20 seconds stops capture. A microphone gap over two seconds triggers mute. The menu waits for the paired tab to return. The Mac keeps the original display list. Reconnecting starts with the microphone and camera off.
6. **End the session.** Close on either device, lock the Mac, let the Mac sleep or quit Pocketdive. The parent pipe owns the helper’s lifetime. Closing it cancels both active connections and pending retries. The app attempts to mute Skydive and restore the previous input on disconnect.

## Recovery after approval

- After approval, the phone encrypts the rotating recovery key, connection mode and selected display label with a non-exportable AES-GCM key held in IndexedDB. Only the ciphertext and a fresh IV go in [sessionStorage](https://developer.mozilla.org/en-US/docs/Web/API/Window/sessionStorage). When storage is unavailable, the key stays in memory and a reload requires a new scan. A copied tab value alone cannot reconnect in another browser profile. Same-origin code can use the stored key. The browser may copy tab storage when duplicating or restoring a tab. Treat it as private. The original QR and recovery credentials stay out of subsequent URLs.
- When the phone returns, it generates a new random 256-bit room key and seals it using AES-GCM under the recovery key. The pairing service stores the sealed request for up to 60 seconds under the recovery key’s digest. The Mac checks only while disconnected, backing off to one check every 12 seconds. A waiting Mac has no open media transport. A wake request alone cannot authorize screen or mic access.
- Each attempt uses the normal room ownership, nonce, description encryption, DTLS and enrollment checks. A failed attempt can be replaced without consuming the original approval. One peer is served at a time. The Mac rotates the recovery key on success, retaining the preceding key until the phone acknowledges the new connection. Older Mac helpers retain their original limits and memory-only recovery.
- Explicit Close clears the tab’s key. The peers send an end message on the channel and a best-effort sealed revocation in a separate cache entry for up to five minutes. Offline devices can miss that notice. End the session on the Mac if the tab is lost. A disconnected Mac can otherwise remain waiting indefinitely. Mac lock, sleep, quit or End session always revokes a menu grant locally.
- Desktop website sessions keep the Mac tab’s existing display tracks and local voice connection. After a verified reconnect, only still-live, previously approved tracks are reattached. Refreshing the Mac tab ends browser sharing. WebSocket control pongs keep the idle local voice bridge connected even if JavaScript timers slow down. Pongs cannot extend the timeout on missing microphone audio.

## What each path supports

| | Menu QR → phone browser | Desktop website → phone browser | Private R1 viewer |
| --- | --- | --- | --- |
| Mac side | Menu app with bundled helper | Desktop Chrome tab, optional local voice connection | Menu app with private sharing |
| Pairing | Single-use QR and six digits entered on the Mac | Five-minute QR and six digits entered in the desktop browser | Reusable R1 invitation, certificate pin and secure device storage |
| Network | WebRTC with STUN and Cloudflare TURN for enrolled Macs | WebRTC with ICE and STUN | Routable private IPv4 |
| Displays | All active at pairing, one streamed at a time | Multiple display, tab or window tracks, each approved in Chrome | Main display by default, main plus first extended display with Mac opt-in |
| Camera | Floating Mac panel, on demand | Visible Mac video or picture-in-picture | QR scanner only |
| Microphone | Phone audio directly to the helper | Browser audio track to the local voice bridge or manual output | PCM over pinned WebSocket |

The desktop website derives its six digits from the offer and answer DTLS fingerprints. Both clients require a single SHA-256 identity per description. After the data channel opens the desktop user has one attempt and up to a minute to enter the digits. A separate browser prompt controls each display or tab. The menu runs one helper at a time. The desktop website is an independent fallback in Settings. Its optional voice connection uses a short-lived app URL, a loopback WebSocket on TCP 49877, mutual HMAC proofs and separate Mac approval. The website cannot use the private R1 session socket. The Pocketdive bundle IDs and Keychain services are new. Older native installations may need fresh permissions and pairing.

## Screens, voice and camera

The menu path uses two encrypted WebRTC data channels. The display stream uses JPEG images up to 1280 pixels wide and 15 frames per second. The phone asks for a frame when the prior one decodes. Phone camera images are scaled to at most 840 pixels on the long side and sent back in chunks. While the microphone is active the phone caps the long side at 640 pixels and skips photos when audio is backed up. The Mac bounds the frame size and checks the JPEG dimensions before displaying it. The preview must be visible to Skydive. The phone camera and microphone start off and stop when the phone browser hides the page.

An AudioWorklet sends 20 ms of mono 24 kHz signed 16-bit PCM per message. The Mac routes it to the installed BlackHole 2ch virtual microphone. With both advanced voice settings enabled, Pocketdive switches the default input and tries to operate Skydive’s voice button through Accessibility. Other apps using the Mac input may hear the phone. The automation relies on English button labels and the launcher shortcut. Check Listening, mute and the restored input.

For a menu session with **Sync Skydive’s mic** enabled, the helper advertises stop support at pairing. The phone waits for the Mac to report Skydive’s active mic control before displaying **Skydive is listening**. Mac 0.5.3 advertises `micMeter`. On each Unmute the phone sends `mic` and a random turn number before any PCM on the ordered data channel. A timed-out turn stays muted even if delayed PCM arrives. A new turn needs another explicit Unmute.

Core Audio pulls 20 ms of audio at a time from a bounded buffer. Two output buffers remain in circulation and play silence when network data runs out. Up to 600 ms of PCM can arrive in a burst. Excess data replaces the oldest samples. A stall in output callbacks triggers a restart on the next incoming audio packet. Mute stops the queue and discards pending samples.

For each active turn, the Mac sends peak levels from buffers submitted to the virtual device back to the same phone over WebRTC. Silence produces a zero level. A lack of samples produces no level, so the phone can stop a stalled microphone and prompt for a retry while the camera and screen remain connected. The meter cannot confirm that Skydive recognized speech. Older apps use the original PCM protocol and show outgoing levels on the phone.

**Mute** and **Stop listening** stop browser capture and send a numbered stop request. The helper stops playback first. A retry can check Skydive while the phone remains muted. Only voice-enabled sessions that have sent audio can initiate the Mac check. The Mac cancels pending startup, presses only a known mute or cancel control and checks for a stable muted state. It defers switching back to the physical input if it cannot confirm. In that case, check Skydive and retry. The phone ignores stale results and displays a warning on timeout. These checks read the launcher controls and do not inspect speech or stop a running task.

Touch gestures only affect the phone view. All hosts reject or ignore remote keyboard and pointer operations. Skydive can act on voice. Mac audio is not streamed back to the phone.

## Away from home

During an active session Pocketdive asks macOS to prevent idle system sleep. The normal screen lock still applies. Users never have to run a server or open a Mac tab for the menu path. Vercel handles pairing and reconnection. The session data flows over WebRTC. STUN helps discover routes that work across networks. When neither endpoint can reach the other directly, a [TURN server](https://webrtc.org/getting-started/turn-server) can forward encrypted packets.

The production service supports [Cloudflare TURN for enrolled menu hosts](Web/README.md#cloudflare-turn). The Mac authenticates to the pairing function at room creation and again after decrypting the phone’s hello. The function checks the room owner, enrollment, presence of a hello and rate limits. It requests temporary credentials with a two-hour lifetime. The Mac includes them in the encrypted offer to the phone browser. Cloudflare can observe traffic metadata. The long-lived service token stays on the server. If credential issuance fails, Pocketdive can still try a direct connection.

Pair in person before leaving and keep the same phone tab open. Changing networks or expiration of a TURN route can interrupt transport. On a new negotiation the enrolled Mac requests fresh credentials. The approval has no fixed session deadline. The phone pauses capture in the background and returns to the selected display when the tab resumes. Starting a new session requires access to the Mac. Pocketdive cannot wake or unlock it remotely.

## Verification boundaries

The tests exercise the real signaling service and encrypted transport with simulated displays, camera and microphone data. WebKit and Chromium tests interrupt a direct connection and force reconnection through production Cloudflare TURN. They check the selected WebRTC route and require fresh consent to resume the microphone and camera. Separate browser tests cover a controlled Chrome sample tab, refusal, room deletion, replay and a local TURN server. The iOS build is unsigned. Windows is cross-compiled only. A separate physical iPhone browser test with Mac 0.4.2 confirmed the phone camera preview and a spoken request acted on by Skydive. Verify repeatable cold starts, multiple physical monitors, input restoration across interruption paths and real Wi-Fi to cellular handoff before a public release. Public distribution of the Mac app and its included microphone component still needs a licensing review, Developer ID signing and notarization.
