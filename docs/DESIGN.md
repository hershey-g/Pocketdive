# Pairhop design notes

Connection paths, protocol and limits are in [ARCHITECTURE](../ARCHITECTURE.md). The file map is in [HANDOFF](../HANDOFF.md#6-change-the-code). This page covers the choices to keep when changing things.

## Shape

- **Mac menu app (Swift)** owns UI, permissions, approvals and lifetime.
- **Go helper** owns networking and capture. They talk in text lines over stdin and stdout. Secrets go on stdin, never argv. The helper exits when the pipe closes.
- **iPhone app (SwiftUI)**, **Pairhop XR (Android)** and **browser client (React)** are the viewers.
- **Pairing service** (Vercel function or Cloudflare Worker, one shared core) only passes sealed signaling. Live media does not go through it.

## Interface rules

- One helper and one connected peer at a time. A Mac-confirmed switch between the saved iPhone path and private XR sharing retires the old helper and releases its mic before starting the new listener. The new viewer connects separately and makes its own control and display requests.
- New protocol features are optional fields or a negotiated version, so old clients keep working.
- Names, keychain services, URL schemes and wire strings from Pocketdive are part of the contract. Do not rename them.
- Gestures in the browser change the local view only.
- Reconnect restores the view. In the browser, mic and camera come back off. XR saves each computer’s display choice, view settings and second-window preference. It can reopen a second window when the display is shared and the XR system supports it.
- An XR session begins with an explicit saved-computer start action. Start with mic on is a per-computer choice and defaults to off. Automatic recovery after an interruption comes back muted.
- Direct touch and trackpad share the same control grant. Trackpad movement is local and Drop sends the whole drag. Only the focused window can send input. The Mac user can revoke a remembered control approval from Settings.
- Live media is bounded: capped frame size and rate, bounded audio buffer, clear on stall.

## UI

Match the style of the surface being edited.

| Surface | Style | Source |
| --- | --- | --- |
| pairhop.app | Static HTML and CSS, no build step. Manrope. Navy `#14213d`, teal `#12c2b0`, yellow `#ffc94a`. Color blocks, pill buttons, light and dark. | `Web/landing/` |
| Browser viewer | React. DM Sans. Pale blue ground, blue `#0857c5`. | `Web/src/` |
| Pairhop XR | Android system fonts, dark ink ground, compact controls and teal status accents. | `Android/` |
| iPhone and Mac | SwiftUI system fonts, SF Symbols. Dark ink ground with blue accents. Menu is 358 points wide. | `Pairhop.swift`, `Mac/Panel.swift` |

- Brand: lowercase "pairhop" wordmark with the hop arc on the web, "Pairhop" in text. Tagline "Pair once. Hop anywhere."
- Say "by Hershey G", and keep the Pocketdive credit and the OpenAI non-affiliation line on the site and README.

## Behaviour and copy

- Distinguish audio sent from Skydive listening. A mic meter reports audio activity and cannot confirm that Skydive is listening or understood the user.
- Errors say what happened and what to do next, such as "That code didn't match. Scan a new code to try again."
- Ask before forgetting a device. Keep a visible way to stop control and end a session.
- Unfinished platforms read "coming soon". The TestFlight button stays off until the link works (`Web/landing/config.js`).
- Keep analytics and third-party scripts off the pairing surface.
