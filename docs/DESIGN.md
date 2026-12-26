# Pairhop design notes

Connection paths, protocol and limits are in [ARCHITECTURE](../ARCHITECTURE.md). The file map is in [HANDOFF](../HANDOFF.md#6-change-the-code). This page covers the choices to keep when changing things.

## Shape

- **Mac menu app (Swift)** owns UI, permissions, approvals and lifetime.
- **Go helper** owns networking and capture. They talk in text lines over stdin and stdout. Secrets go on stdin, never argv. The helper exits when the pipe closes.
- **iPhone app (SwiftUI)** and the **browser client (React)** are the viewers.
- **Pairing service** (Vercel function or Cloudflare Worker, one shared core) only passes sealed signaling. Live media does not go through it.

## Interface rules

- One helper and one connected peer at a time.
- New protocol features are optional fields or a negotiated version, so old clients keep working.
- Names, keychain services, URL schemes and wire strings from Pocketdive are part of the contract. Do not rename them.
- Gestures in the browser change the local view only.
- Reconnect restores the view. In the browser, mic and camera come back off.
- Live media is bounded: capped frame size and rate, bounded audio buffer, clear on stall.

## UI

Three visual styles exist. Match the one you are editing. Do not merge them without being asked (inferred, please confirm).

| Surface | Style | Source |
| --- | --- | --- |
| pairhop.app | Static HTML and CSS, no build step. Manrope. Navy `#14213d`, teal `#12c2b0`, yellow `#ffc94a`. Color blocks, pill buttons, light and dark. | `Web/landing/` |
| Browser viewer | React. DM Sans. Pale blue ground, blue `#0857c5`. | `Web/src/` |
| iPhone and Mac | SwiftUI system fonts, SF Symbols. Dark ink ground with blue accents. Menu is 358 points wide. | `Pairhop.swift`, `Mac/Panel.swift` |

- Brand: lowercase "pairhop" wordmark with the hop arc on the web, "Pairhop" in text. Tagline "Pair once. Hop anywhere."
- Say "by Hershey G", and keep the Pocketdive credit and the OpenAI non-affiliation line on the site and README.

## Behaviour and copy

- Show state in plain words: Mic on, Mic off, Skydive is listening, Ready for a screen.
- Do not claim more than is known. The mic meter shows audio sent, not speech recognised.
- Errors say what happened and what to do next, such as "That code didn't match. Scan a new code to try again."
- Ask before forgetting a device. Keep a visible way to stop control and end a session.
- Unfinished platforms read "coming soon". The TestFlight button stays off until the link works (`Web/landing/config.js`).
- Keep analytics and third-party scripts off the pairing surface.
